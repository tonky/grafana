package orgs

import (
	"testing"

	"github.com/stretchr/testify/require"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/grafana/grafana/pkg/tests/apis/provisioning/common"
	"github.com/grafana/grafana/pkg/tests/testinfra"
)

var env = common.NewSharedEnv(
	func(opts *testinfra.GrafanaOpts) {
		opts.SecretsManagerEnableDBMigrations = true
	},
	common.WithoutExportFeatureFlag,
	// Enable GitHub connections so the connection usage-stats test can create them.
	common.WithConnectionTypes([]string{"github"}),
)

func sharedHelper(t *testing.T) *common.ProvisioningTestHelper {
	return common.SharedHelper(t, env)
}

func cleanupAllRepos(t *testing.T, h *common.ProvisioningTestHelper) {
	t.Helper()
	h.CleanupAllRepos(t)
	// CleanupAllRepos returns early when its first List errors; verify the
	// scoped namespace is actually empty before the next test starts.
	list, err := h.Repositories.Resource.List(t.Context(), metav1.ListOptions{})
	require.NoError(t, err, "list repositories after cleanup in namespace %s", h.Namespace)
	require.Empty(t, list.Items, "repositories remain after cleanup in namespace %s", h.Namespace)
}

func TestMain(m *testing.M) {
	env.RunTestMain(m)
}
