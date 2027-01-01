package notify

import (
	"slices"
	"testing"
	"testing/synctest"
)

func TestReleasePreservesOrderAndRejectsLateCallbacks(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var got []int
		resume := make(chan struct{})
		d := New(func(v int) {
			if v == 2 {
				<-resume
			}
			got = append(got, v)
		})
		d.Send(1)
		returned := false
		go func() {
			d.Send(2)
			returned = true
		}()
		synctest.Wait()
		if returned || !slices.Equal(got, []int{1}) {
			t.Error("normal delivery returned before writing")
		}
		d.Release()
		d.Release()
		synctest.Wait()
		if !returned {
			t.Error("callback still owns the feed lock")
		}
		d.Send(3)
		drained := false
		go func() {
			d.Wait()
			drained = true
		}()
		synctest.Wait()
		if drained || !slices.Equal(got, []int{1}) {
			t.Error("an event or the final reply overtook the blocked frame")
		}
		close(resume)
		synctest.Wait()
		d.Send(4)
		d.Wait()
		if !drained || !slices.Equal(got, []int{1, 2, 3}) {
			t.Fatal("late, missing or unordered events", got)
		}
	})
}
