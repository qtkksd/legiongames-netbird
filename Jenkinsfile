// NetBird local Jenkins build/test/sign + channel-aware publish.
//
// Channels:
//   - JOB_NAME containing "-stg"  -> stg: publishes under /pkgs/netbird/stg/...
//     (never touches production /pkgs/netbird/v<version>, artifact-signatures/tag
//     or /pkgs/netbird/latest).
//   - JOB_NAME containing "-prod" -> prod: requires manual Jenkins input approval
//     before publishing /pkgs/netbird/v<version>, artifact-signatures/tag/v<version>,
//     artifact-signatures/keys and /pkgs/netbird/latest.
// Explicit CHANNEL parameter overrides the inference. Unknown names default to stg.
//
// Local artifacts built by this pipeline (no GitHub Actions runners/artifacts):
//   - Linux amd64/arm64: client netbird.bin, .deb and .rpm packages (Docker
//     golang:1.26-alpine + nfpm), signed with client/cmd/signer.
//   - Windows amd64/arm64: client netbird.exe, Wails3 UI netbird-ui.exe, NSIS
//     installer .exe and MSI .msi built on VM400 `win-build` (labels
//     windows/windows-msys2) with cached portable toolchains, then signed on
//     the Jenkins controller with the same OpenBao key.
//   - No macOS build stages or jobs; macOS remains on GitHub Actions.
//
// Publishing is channel-aware and mutations in netbird_pkgs.sh are atomic with
// rollback on failure; production requires manual input approval.
pipeline {
  agent none
  options { timestamps(); disableConcurrentBuilds() }
  parameters {
    choice(name: 'CHANNEL', choices: ['auto', 'stg', 'prod'],
      description: 'Publish channel. auto = infer -stg/-prod from JOB_NAME (default stg).')
    string(name: 'VERSION', defaultValue: '',
      description: 'Optional version override without leading v (e.g. 0.79.0-awg.18). Empty = exact git tag or 0.0.0-dev.<sha7>.')
    string(name: 'MIN_SUPPORTED', defaultValue: '0.0.0',
      description: 'Manifest min_supported value.')
  }
  stages {
    stage('Checkout and metadata') {
      agent { label 'controller' }
      steps {
        checkout scm
        script {
          def jobName = (env.JOB_NAME ?: '')
          def inferred = jobName.contains('-stg') ? 'stg' : (jobName.contains('-prod') ? 'prod' : 'stg')
          def channel = (params.CHANNEL && params.CHANNEL != 'auto') ? params.CHANNEL : inferred
          if (!(channel in ['stg', 'prod'])) { error "Invalid channel: ${channel}" }
          env.NETBIRD_CHANNEL = channel
          def full = sh(script: 'git rev-parse HEAD', returnStdout: true).trim()
          def shortSha = sh(script: 'git rev-parse --short=7 HEAD', returnStdout: true).trim()
          def exact = sh(script: "git describe --tags --exact-match 2>/dev/null | grep -E '^v[0-9]' || true", returnStdout: true).trim()
          def vparam = (params.VERSION ?: '').trim()
          def version
          if (vparam) {
            version = vparam.startsWith('v') ? vparam.substring(1) : vparam
          } else if (exact) {
            version = exact.startsWith('v') ? exact.substring(1) : exact
          } else {
            version = "0.0.0-dev.${shortSha}"
          }
          env.NETBIRD_VERSION = version
          env.NETBIRD_TAG = "v${version}"
          env.NETBIRD_EXACT_TAG = exact
          env.NETBIRD_COMMIT_FULL = full
          env.NETBIRD_COMMIT_SHORT = shortSha
          env.NETBIRD_BUILD_DATE = sh(script: 'date -u +%Y-%m-%dT%H:%M:%SZ', returnStdout: true).trim()
          env.NETBIRD_BUILD = (env.BUILD_NUMBER ?: '0').trim()
          def minSup = (params.MIN_SUPPORTED ?: '0.0.0').trim()
          env.NETBIRD_MIN_SUPPORTED = minSup ?: '0.0.0'
          echo "NetBird metadata: channel=${env.NETBIRD_CHANNEL} version=${env.NETBIRD_VERSION} tag=${env.NETBIRD_TAG} exact=${env.NETBIRD_EXACT_TAG} commit=${env.NETBIRD_COMMIT_SHORT} build=${env.NETBIRD_BUILD}"
        }
      }
    }
    stage('Test (Go in Docker)') {
      agent { label 'controller' }
      steps {
        sh '''#!/bin/bash
set -euo pipefail
HOSTWS=$(printf '%s' "$WORKSPACE" | sed 's#^/var/jenkins_home#/root/jenkins/home#')
mkdir -p dist/jenkins dist/.ci-cache/home dist/.ci-cache/go-build dist/.ci-cache/go-mod dist/.ci-cache/gopath dist/.ci-cache/bin
docker run --rm -u 0:0 \
  -v "$HOSTWS:/src" -w /src \
  -v "$HOSTWS/dist/.ci-cache:/ci-cache" \
  -e HOME=/ci-cache/home \
  -e GOCACHE=/ci-cache/go-build \
  -e GOMODCACHE=/ci-cache/go-mod \
  -e GOPATH=/ci-cache/gopath \
  -e GOTOOLCHAIN=local \
  golang:1.26 sh -c 'getent group 1000 >/dev/null || groupadd -g 1000 builder; id -u builder >/dev/null 2>&1 || useradd -u 1000 -g 1000 -m builder; exec setpriv --reuid=1000 --regid=1000 --clear-groups sh scripts/jenkins/netbird_in_container.sh test'
'''
      }
    }
    stage('Build Linux packages (Docker)') {
      agent { label 'controller' }
      steps {
        sh '''#!/bin/bash
set -euo pipefail
HOSTWS=$(printf '%s' "$WORKSPACE" | sed 's#^/var/jenkins_home#/root/jenkins/home#')
rm -rf dist/jenkins/artifacts
mkdir -p dist/jenkins dist/.ci-cache/home dist/.ci-cache/go-build dist/.ci-cache/go-mod dist/.ci-cache/gopath dist/.ci-cache/bin
docker run --rm -u "$(id -u):$(id -g)" \
  -v "$HOSTWS:/src" -w /src \
  -v "$HOSTWS/dist/.ci-cache:/ci-cache" \
  -e HOME=/ci-cache/home \
  -e GOCACHE=/ci-cache/go-build \
  -e GOMODCACHE=/ci-cache/go-mod \
  -e GOPATH=/ci-cache/gopath \
  -e GOTOOLCHAIN=local \
  -e CGO_ENABLED=0 \
  -e NETBIRD_VERSION="$NETBIRD_VERSION" \
  -e NETBIRD_COMMIT_FULL="$NETBIRD_COMMIT_FULL" \
  -e NETBIRD_BUILD_DATE="$NETBIRD_BUILD_DATE" \
  golang:1.26-alpine sh scripts/jenkins/netbird_in_container.sh build-linux
'''
      }
    }
    stage('Build Windows artifacts (VM400)') {
      agent { label 'windows' }
      steps {
        script {
          checkout([$class: 'GitSCM',
            branches: [[name: env.NETBIRD_COMMIT_FULL]],
            extensions: scm.extensions,
            userRemoteConfigs: scm.userRemoteConfigs])
        }
        bat '''powershell -NoProfile -ExecutionPolicy Bypass -File scripts\\jenkins\\netbird_windows_build.ps1 -Version "%NETBIRD_VERSION%" -Commit "%NETBIRD_COMMIT_FULL%" -BuildDate "%NETBIRD_BUILD_DATE%" -BuildNumber "%NETBIRD_BUILD%" -ArtifactsDir "dist\\jenkins\\artifacts" -ToolchainsDir "C:\\jenkins\\toolchains"
'''
        stash name: 'netbird-windows-artifacts', includes: 'dist/jenkins/artifacts/windows/**', allowEmpty: false
      }
    }
    stage('Sign Linux and Windows artifacts (Docker)') {
      agent { label 'controller' }
      steps {
        sh 'rm -rf dist/jenkins/artifacts/windows'
        unstash 'netbird-windows-artifacts'
        sh '''#!/bin/bash
set -euo pipefail
HOSTWS=$(printf '%s' "$WORKSPACE" | sed 's#^/var/jenkins_home#/root/jenkins/home#')
mkdir -p dist/jenkins dist/.ci-cache/home dist/.ci-cache/go-build dist/.ci-cache/go-mod dist/.ci-cache/gopath dist/.ci-cache/bin
keyfile="$WORKSPACE/dist/jenkins/.netbird-signing-key.pem"
rm -f "$keyfile"
cleanup() { rm -f "$keyfile"; }
trap cleanup EXIT
bash scripts/jenkins/netbird_secret.sh "$NETBIRD_CHANNEL" "$keyfile"
docker run --rm -u "$(id -u):$(id -g)" \
  -v "$HOSTWS:/src" -w /src \
  -v "$HOSTWS/dist/.ci-cache:/ci-cache" \
  -v "$HOSTWS/dist/jenkins/.netbird-signing-key.pem:/run/secrets/netbird-signing-key.pem:ro" \
  -e HOME=/ci-cache/home \
  -e GOCACHE=/ci-cache/go-build \
  -e GOMODCACHE=/ci-cache/go-mod \
  -e GOPATH=/ci-cache/gopath \
  -e GOTOOLCHAIN=local \
  -e CGO_ENABLED=0 \
  -e NETBIRD_VERSION="$NETBIRD_VERSION" \
  -e NETBIRD_SIGNING_KEY_FILE=/run/secrets/netbird-signing-key.pem \
  golang:1.26-alpine sh scripts/jenkins/netbird_in_container.sh sign-all
rm -f "$keyfile"
trap - EXIT
bash scripts/jenkins/netbird_pkgs.sh verify-artifacts dist/jenkins/artifacts "$NETBIRD_VERSION"
'''
        archiveArtifacts artifacts: 'dist/jenkins/artifacts/**', fingerprint: true
      }
    }
    stage('Publish (channel-aware)') {
      agent { label 'controller' }
      steps {
        script {
          if (env.NETBIRD_CHANNEL == 'prod') {
            if (!env.NETBIRD_EXACT_TAG && !(params.VERSION?.trim())) {
              error "Production publish requires an exact v* tag commit or explicit VERSION parameter (derived version=${env.NETBIRD_VERSION}). Use Jenkinsfile.publish to promote a staged release."
            }
            if (env.NETBIRD_VERSION ==~ /^0\.0\.0-dev\..*/) {
              error "Refusing to publish a derived development version (${env.NETBIRD_VERSION}) to production."
            }
            timeout(time: 72, unit: 'HOURS') {
              input message: "Approve NetBird PRODUCTION publish ${env.NETBIRD_TAG} (commit ${env.NETBIRD_COMMIT_SHORT}, build ${env.NETBIRD_BUILD}) to /pkgs/netbird/${env.NETBIRD_TAG}, artifact-signatures/tag/${env.NETBIRD_TAG} and latest? This local pipeline publishes signed Linux amd64/arm64 binaries + .deb/.rpm and Windows amd64/arm64 client/UI/NSIS/MSI installers; macOS remains on GitHub Actions.",
                    ok: 'Approve production publish'
            }
            sh '''#!/bin/bash
set -euo pipefail
bash scripts/jenkins/netbird_pkgs.sh publish-prod \
  dist/jenkins/artifacts \
  "$NETBIRD_VERSION" "$NETBIRD_COMMIT_SHORT" "$NETBIRD_COMMIT_FULL" \
  "$NETBIRD_BUILD" "$NETBIRD_MIN_SUPPORTED" "$WORKSPACE/signrepo"
'''
          } else {
            sh '''#!/bin/bash
set -euo pipefail
bash scripts/jenkins/netbird_pkgs.sh stage-stg \
  dist/jenkins/artifacts \
  "$NETBIRD_VERSION" "$NETBIRD_COMMIT_SHORT" "$NETBIRD_COMMIT_FULL" \
  "$NETBIRD_BUILD" "$NETBIRD_MIN_SUPPORTED" "$WORKSPACE/signrepo"
'''
          }
        }
      }
    }
  }
  post {
    success {
      echo "NetBird build finished (channel=${env.NETBIRD_CHANNEL}, version=${env.NETBIRD_TAG})."
    }
    failure {
      echo "NetBird build failed. Publish/promote mutations are atomic and rolled back on error; check the failing stage log, fix it and rebuild."
    }
  }
}
