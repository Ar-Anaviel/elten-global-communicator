package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"io"
	"os"

	"egc.local/sessionvault/transfer"
	"go.mau.fi/whatsmeow"
)

type fetchFile func(context.Context, whatsmeow.DownloadableMessage, whatsmeow.File) error
type uploadReader func(context.Context, io.Reader, io.ReadWriteSeeker, whatsmeow.MediaType) (whatsmeow.UploadResponse, error)

func checkedFileDownload(ctx context.Context, file *mediaDownload, meta *mediaInfo, target *os.File, download fetchFile) (response, int) {
	timer := timerFor(ctx)
	timer.enter(mediaPrepare)
	if file.wire == 0 || meta.wireSize() != file.wire || ctx.Err() != nil {
		return fail("unavailable"), 0
	}
	if target.Truncate(0) != nil {
		return fail("media_storage"), 0
	}
	if _, err := target.Seek(0, io.SeekStart); err != nil {
		return fail("media_storage"), 0
	}
	policy := &voicePolicy{path: file.path, wire: file.wire, stream: true}
	dst := transfer.File{File: target, Context: ctx}
	timer.enter(mediaDownloadPhase)
	err := download(context.WithValue(ctx, voiceContext{}, policy), file, dst)
	timer.enter(mediaVerify)
	if err != nil || ctx.Err() != nil || !policy.started.Load() {
		return downloadFailure(ctx, err)
	}
	stat, err := target.Stat()
	if err != nil {
		return fail("media_storage"), 0
	}
	if uint64(stat.Size()) != meta.Bytes || meta.Kind == "voice" && !opusFile(target) {
		return fail("media_response"), 0
	}
	if _, err = target.Seek(0, io.SeekStart); err != nil {
		return fail("media_storage"), 0
	}
	digest := sha256.New()
	n, err := io.Copy(digest, dst)
	if err != nil || uint64(n) != meta.Bytes || !bytes.Equal(digest.Sum(nil), file.digest) {
		return downloadFailure(ctx, err)
	}
	return nil, 0
}

func checkedFileUpload(ctx context.Context, source *os.File, kind whatsmeow.MediaType, upload uploadReader) (whatsmeow.UploadResponse, response) {
	timer := timerFor(ctx)
	timer.enter(mediaPrepare)
	var zero whatsmeow.UploadResponse
	stat, err := source.Stat()
	if err != nil || !stat.Mode().IsRegular() {
		return zero, fail("media_storage")
	}
	size := uint64(stat.Size())
	wire := mediaWireSize(size)
	if wire == 0 || ctx.Err() != nil {
		return zero, fail("unavailable")
	}
	if _, err = source.Seek(0, io.SeekStart); err != nil {
		return zero, fail("media_storage")
	}
	encrypted, err := transfer.Temp()
	if err != nil {
		return zero, fail("media_storage")
	}
	defer os.Remove(encrypted.Name())
	defer encrypted.Close()
	digest := sha256.New()
	plain := &io.LimitedReader{R: transfer.File{File: source, Context: ctx}, N: stat.Size()}
	reader := io.TeeReader(plain, digest)
	ctx = context.WithValue(ctx, uploadContext{}, kind)
	ctx = context.WithValue(ctx, uploadWireSize{}, wire)
	timer.enter(mediaUpload)
	result, err := upload(ctx, reader, transfer.File{File: encrypted, Context: ctx}, kind)
	timer.enter(mediaVerify)
	if err == nil {
		after, statErr := source.Stat()
		if statErr != nil || plain.N != 0 || stat.Size() != after.Size() || !stat.ModTime().Equal(after.ModTime()) || ctx.Err() != nil {
			return zero, fail("unavailable")
		}
	}
	return validateUpload(result, err, size, digest.Sum(nil))
}

func forwardFile(ctx context.Context, file *mediaDownload, meta *mediaInfo, verify func() string, download fetchFile, upload uploadReader) (whatsmeow.UploadResponse, response) {
	var zero whatsmeow.UploadResponse
	target, err := transfer.Temp()
	if err != nil {
		return zero, fail("media_storage")
	}
	defer os.Remove(target.Name())
	defer target.Close()
	if failure, status := checkedFileDownload(ctx, file, meta, target, download); failure != nil {
		if timer := timerFor(ctx); timer != nil {
			timer.trace.HTTP = status
		}
		return zero, failure
	}
	if reason := verify(); reason != "" {
		return zero, fail(reason)
	}
	return checkedFileUpload(ctx, target, file.kind, upload)
}
