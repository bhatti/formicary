// SPDX-License-Identifier: AGPL-3.0-or-later

package admin

import (
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	common "plexobject.com/formicary/internal/types"
)

func setRequestState(t *testing.T, f *approvalControllerFixture, state common.RequestState) {
	t.Helper()
	require.NoError(t, f.locator.DB.Table("formicary_job_requests").
		Where("id = ?", f.savedReq.ID).Update("job_state", string(state)).Error)
}

// A request queued for a disabled definition reads PENDING with no error; the single-request read (GetJobRequest, used by the view page and the API) says why and stops once enabled; list queries do not compute it.
func Test_ShouldExplainPendingRequestOfDisabledJobDefinition(t *testing.T) {
	f := newApprovalControllerFixture(t, nil)
	setRequestState(t, f, common.PENDING)

	read := func() string {
		req, err := f.jm.GetJobRequest(f.qc, f.savedReq.ID)
		require.NoError(t, err)
		return req.PendingReason
	}
	assert.Empty(t, read(), "an enabled definition has nothing to explain")

	require.NoError(t, f.jm.DisableJobDefinition(f.qc, f.jobDef.ID))
	reason := read()
	assert.Contains(t, reason, "is disabled")
	assert.Contains(t, reason, f.jobDef.JobType)

	setRequestState(t, f, common.EXECUTING)
	assert.Empty(t, read(), "only PENDING requests are explained")

	setRequestState(t, f, common.PENDING)
	require.NoError(t, f.jm.EnableJobDefinition(f.qc, f.jobDef.ID))
	assert.Empty(t, read(), "the reason disappears once the definition is enabled")
}
