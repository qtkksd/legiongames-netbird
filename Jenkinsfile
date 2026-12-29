// NetBird local Jenkins build/test + channel-aware publish.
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
// Real local Linux pipeline: Go test in Docker golang:1.26-alpine, linux/amd64
// and linux/arm64 client binaries built with the same ldflags/tags as GoReleaser,
// signed with ./client/cmd/signer using OpenBao key material fetched by bao-get.
//
// Gaps (not faked):
//   - The Windows UI/installer pipeline (Wails/NSIS/MSI) is NOT built here; the
//     local Docker pipeline produces Linux update binaries only. Windows
//     artifacts can be added to a staging version directory by a separate job
//     and will be preserved/included when promoting; otherwise prod manifests
//     contain only linux_* assets.
//   - No macOS build stages or jobs.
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
mkdir -p dist/jenkins dist/.ci-cache/home dist/.ci-cache/go-build dist/.ci-cache/go-mod dist/.ci-cache/gopath
docker run --rm -u "$(id -u):$(id -g)" \
  -v "$HOSTWS:/src" -w /src \
  -v "$HOSTWS/dist/.ci-cache:/ci-cache" \
  -e HOME=/ci-cache/home \
  -e GOCACHE=/ci-cache/go-build \
  -e GOMODCACHE=/ci-cache/go-mod \
  -e GOPATH=/ci-cache/gopath \
  -e GOTOOLCHAIN=local \
  -e CGO_ENABLED=0 \
  golang:1.26-alpine sh scripts/jenkins/netbird_in_container.sh test
'''
      }
    }
    stage('Build and sign Linux artifacts (Docker)') {
      agent { label 'controller' }
      steps {
        sh '''#!/bin/bash
set -euo pipefail
HOSTWS=$(printf '%s' "$WORKSPACE" | sed 's#^/var/jenkins_home#/root/jenkins/home#')
mkdir -p dist/jenkins dist/.ci-cache/home dist/.ci-cache/go-build dist/.ci-cache/go-mod dist/.ci-cache/gopath
keyfile="$WORKSPACE/dist/jenkins/.netbird-signing-key.pem"
rm -f "$keyfile"
trap 'rm -f "$keyfile"' EXIT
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
  -e NETBIRD_COMMIT_FULL="$NETBIRD_COMMIT_FULL" \
  -e NETBIRD_BUILD_DATE="$NETBIRD_BUILD_DATE" \
  -e NETBIRD_SIGNING_KEY_FILE=/run/secrets/netbird-signing-key.pem \
  golang:1.26-alpine sh scripts/jenkins/netbird_in_container.sh build-sign
rm -f "$keyfile"
trap - EXIT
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
              input message: "Approve NetBird PRODUCTION publish ${env.NETBIRD_TAG} (commit ${env.NETBIRD_COMMIT_SHORT}, build ${env.NETBIRD_BUILD}) to /pkgs/netbird/${env.NETBIRD_TAG}, artifact-signatures/tag/${env.NETBIRD_TAG} and latest? This local pipeline publishes Linux amd64/arm64 signed artifacts only; no Windows/macOS artifacts.",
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
}
