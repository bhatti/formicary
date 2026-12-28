// SPDX-License-Identifier: AGPL-3.0-or-later

package service

import (
	"testing"

	"github.com/stretchr/testify/assert"

	queenTypes "plexobject.com/formicary/queen/types"
)

// The gRPC API must carry the same read-time pending reason as the REST API and the dashboard.
func Test_ShouldCarryPendingReasonToProtoJobRequest(t *testing.T) {
	jr := &queenTypes.JobRequest{ID: "r1", JobType: "demo", PendingReason: "Job definition demo is disabled"}
	assert.Equal(t, "Job definition demo is disabled", toProtoJobRequest(jr).PendingReason)
	assert.Empty(t, toProtoJobRequest(&queenTypes.JobRequest{ID: "r2"}).PendingReason)
}
