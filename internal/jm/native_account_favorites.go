package jm

import "context"

func (n *nativeAccount) favorites(ctx context.Context, folder string, page int, epoch string) (favoritePage, error) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if err := n.snapshot().allows("favorites", epoch); err != nil {
		return favoritePage{}, err
	}
	data, err := n.session.Favorites(ctx, folder, page)
	if err != nil {
		return favoritePage{}, n.finish(err)
	}
	out := favoritePage{Epoch: epoch, Folders: make([]Folder, len(data.Folders)), Items: make([]entry, len(data.Items))}
	for i, f := range data.Folders {
		out.Folders[i] = Folder{ID: f.ID, Name: f.Name}
	}
	for i, item := range data.Items {
		out.Items[i] = nativeEntry(item.ID, item.Title, nil, item.State != "available")
		out.Items[i].State = item.State
	}
	return out, nil
}

func (n *nativeAccount) albumState(ctx context.Context, id string) (*bool, string) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.state != "linked" {
		return nil, ""
	}
	marked, err := n.session.Favorited(ctx, id)
	if n.finish(err) != nil || marked == nil {
		return nil, ""
	}
	return marked, n.epoch
}
