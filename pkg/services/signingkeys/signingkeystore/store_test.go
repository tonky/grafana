package signingkeystore

import (
	"context"
	"fmt"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/grafana/grafana/pkg/infra/db"
	"github.com/grafana/grafana/pkg/services/signingkeys"
	"github.com/grafana/grafana/pkg/tests/testsuite"
	"github.com/grafana/grafana/pkg/util/testutil"
)

func TestMain(m *testing.M) {
	testsuite.Run(m)
}

func TestIntegrationSigningKeyStore(t *testing.T) {
	testutil.SkipIntegrationTestInShortMode(t)

	ctx, store := t.Context(), NewSigningKeyStore(db.InitTestDB(t)) //nolint:staticcheck // legacy shared-DB test setup; migrate to NewTestStore

	t.Run("Should successfully add new singing key", func(_ *testing.T) {
		key, err := store.Add(ctx, &signingkeys.SigningKey{KeyID: "1", AddedAt: time.Now().UTC(), PrivateKey: ""}, false)
		require.NoError(t, err)
		assert.Equal(t, "1", key.KeyID)
	})

	t.Run("Should return old key if already exists", func(_ *testing.T) {
		// try to add the same key again with a different AddedAt
		key2, err := store.Add(ctx, &signingkeys.SigningKey{KeyID: "1", PrivateKey: "", AddedAt: time.Now().Add(10 * time.Minute).UTC()}, false)
		require.ErrorIs(t, err, signingkeys.ErrSigningKeyAlreadyExists)
		assert.Equal(t, "1", key2.KeyID)
	})

	t.Run("Should update old key when force is true", func(t *testing.T) {
		key, err := store.Add(ctx, &signingkeys.SigningKey{KeyID: "2", PrivateKey: "", AddedAt: time.Now().UTC()}, false)
		require.NoError(t, err)
		assert.Equal(t, "2", key.KeyID)

		// try to add the same key again with a different AddedAt and force is true
		key2, err := store.Add(ctx, &signingkeys.SigningKey{KeyID: "2", PrivateKey: "", AddedAt: time.Now().Add(10 * time.Minute).UTC()}, true)
		require.NoError(t, err)
		assert.Equal(t, "2", key2.KeyID)
		assert.NotEqual(t, key.AddedAt, key2.AddedAt)
	})

	t.Run("Should update old key when expired", func(t *testing.T) {
		key, err := store.Add(ctx, &signingkeys.SigningKey{KeyID: "3", PrivateKey: "", AddedAt: time.Now().UTC(), ExpiresAt: &time.Time{}}, false)
		require.NoError(t, err)
		assert.Equal(t, "3", key.KeyID)

		// try to add the same key again with a different AddedAt and force is false
		key2, err := store.Add(ctx, &signingkeys.SigningKey{KeyID: "3", PrivateKey: "", AddedAt: time.Now().Add(10 * time.Minute).UTC()}, false)
		require.NoError(t, err)
		assert.Equal(t, "3", key2.KeyID)
		assert.NotEqual(t, key.AddedAt, key2.AddedAt)
	})

	t.Run("List should return all keys that are not expired", func(t *testing.T) {
		// expire key 3
		_, err := store.Add(ctx, &signingkeys.SigningKey{KeyID: "3", PrivateKey: "", AddedAt: time.Now().UTC(), ExpiresAt: &time.Time{}}, true)
		require.NoError(t, err)

		keys, err := store.List(ctx)
		require.NoError(t, err)
		require.Len(t, keys, 2)
	})
}

func TestIntegrationSigningKeyStoreConcurrentAdd(t *testing.T) {
	testutil.SkipIntegrationTestInShortMode(t)

	const callers = 5
	ctx, dbStore := t.Context(), db.NewTestStore(t)
	store := NewSigningKeyStore(dbStore)

	keys, errs := make([]*signingkeys.SigningKey, callers), make([]error, callers)
	add := func(ctx context.Context, i int) {
		keys[i], errs[i] = store.Add(ctx, &signingkeys.SigningKey{
			KeyID: "1", PrivateKey: fmt.Sprintf("private key %d", i), AddedAt: time.Now().UTC(),
		}, false)
	}

	// The first caller's row stays uncommitted while the others find no row and try to insert theirs.
	var wg sync.WaitGroup
	err := dbStore.InTransaction(ctx, func(txCtx context.Context) error {
		add(txCtx, 0)
		for i := 1; i < callers; i++ {
			wg.Go(func() { add(ctx, i) })
		}
		time.Sleep(250 * time.Millisecond)
		return nil
	})
	wg.Wait()
	require.NoError(t, err)

	require.NoError(t, errs[0])
	for i := range callers {
		if i > 0 {
			require.ErrorIs(t, errs[i], signingkeys.ErrSigningKeyAlreadyExists)
		}
		require.Equal(t, "private key 0", keys[i].PrivateKey)
	}

	stored, err := store.List(ctx)
	require.NoError(t, err)
	require.Len(t, stored, 1)
	require.Equal(t, "private key 0", stored[0].PrivateKey)
}
