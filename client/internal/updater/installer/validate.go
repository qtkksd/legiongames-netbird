package installer

import (
	"fmt"

	goversion "github.com/hashicorp/go-version"
)

func validateTargetVersion(targetVersion string) error {
	if targetVersion == "" {
		return fmt.Errorf("target version cannot be empty")
	}

	if _, err := goversion.NewVersion(targetVersion); err != nil {
		return fmt.Errorf("invalid target version %q: %w", targetVersion, err)
	}

	return nil
}
