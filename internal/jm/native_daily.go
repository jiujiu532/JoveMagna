package jm

import "context"

// 本站只核对关联代次。来源活动、业务日和日历完整性由 SDK 核对。
func (n *nativeAccount) checkedIn(ctx context.Context, epoch string) (*bool, error) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.state != "linked" || epoch != n.epoch {
		return nil, ErrIdentity
	}
	checked, err := n.session.CheckedIn(ctx)
	return checked, n.finish(err)
}
