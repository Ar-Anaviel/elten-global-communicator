package transfer

import (
	"context"
	"os"
)

// File keeps local encryption, verification and streaming cancellable.
// The caller retains ownership of the handle, including after an HTTP upload.
type File struct {
	File    *os.File
	Context context.Context
}

func (f File) Read(p []byte) (int, error) {
	if err := f.Context.Err(); err != nil {
		return 0, err
	}
	return f.File.Read(p)
}

func (f File) Write(p []byte) (int, error) {
	if err := f.Context.Err(); err != nil {
		return 0, err
	}
	return f.File.Write(p)
}

func (f File) ReadAt(p []byte, offset int64) (int, error) {
	if err := f.Context.Err(); err != nil {
		return 0, err
	}
	return f.File.ReadAt(p, offset)
}

func (f File) WriteAt(p []byte, offset int64) (int, error) {
	if err := f.Context.Err(); err != nil {
		return 0, err
	}
	return f.File.WriteAt(p, offset)
}

func (f File) Seek(offset int64, whence int) (int64, error) {
	if err := f.Context.Err(); err != nil {
		return 0, err
	}
	return f.File.Seek(offset, whence)
}

func (f File) Truncate(size int64) error {
	if err := f.Context.Err(); err != nil {
		return err
	}
	return f.File.Truncate(size)
}

func (f File) Stat() (os.FileInfo, error) {
	if err := f.Context.Err(); err != nil {
		return nil, err
	}
	return f.File.Stat()
}
