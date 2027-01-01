// Package notify keeps call events ordered when a bridge session shuts down
// while the host is still reading a previous frame.
package notify

import "sync"

type Delivery[T any] struct {
	mu       sync.Mutex
	write    func(T)
	last     <-chan struct{}
	released chan struct{}
	once     sync.Once
}

func New[T any](write func(T)) *Delivery[T] {
	return &Delivery[T]{write: write, released: make(chan struct{})}
}

// Send normally waits for the full frame. Both clients serialise these
// callbacks under their own feed lock. During shutdown an already dispatched
// callback may still arrive before the feed has been detached.
func (d *Delivery[T]) Send(event T) {
	d.mu.Lock()
	write := d.write
	if write == nil {
		d.mu.Unlock()
		return
	}
	previous, finished := d.last, make(chan struct{})
	d.last = finished
	d.mu.Unlock()
	go func() {
		defer close(finished)
		if previous != nil {
			<-previous
		}
		write(event)
	}()
	select {
	case <-finished:
	case <-d.released:
	}
}

// Release only unblocks the feed callbacks. It never interrupts a write.
func (d *Delivery[T]) Release() {
	if d != nil {
		d.once.Do(func() { close(d.released) })
	}
}

// Wait after detaching the feed and closing its resources, before writing
// the terminal reply. A stale callback cannot enter the next session.
func (d *Delivery[T]) Wait() {
	if d == nil {
		return
	}
	d.mu.Lock()
	d.write = nil
	last := d.last
	d.mu.Unlock()
	if last != nil {
		<-last
	}
}
