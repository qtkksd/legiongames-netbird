package installer

import "context"

type headlessContextKey struct{}

// WithHeadless marks an update as user-triggered headless CLI update: the
// installer must not relaunch the desktop UI when it finishes.
func WithHeadless(ctx context.Context) context.Context {
	return context.WithValue(ctx, headlessContextKey{}, true)
}

// IsHeadless reports whether the update context requested headless mode.
func IsHeadless(ctx context.Context) bool {
	value, _ := ctx.Value(headlessContextKey{}).(bool)
	return value
}
