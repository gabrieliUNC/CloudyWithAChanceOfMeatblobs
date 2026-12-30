//go:build linux

package meatblob

import (
	"errors"
	"os"
	"runtime"

	"golang.org/x/sys/unix"
)

type dirHandle struct {
	fd   int
	path string
}

func ignoringEINTR(fn func() error) error {
	for {
		err := fn()
		if !errors.Is(err, unix.EINTR) {
			return err
		}
	}
}

func openDirHandle(path string) (dirHandle, error) {
	var fd int
	err := ignoringEINTR(func() error {
		var e error
		fd, e = unix.Open(path, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
		return e
	})
	if err != nil {
		return dirHandle{fd: -1}, err
	}
	return dirHandle{fd: fd, path: path}, nil
}

func (d *dirHandle) close() {
	if d.fd >= 0 {
		_ = unix.Close(d.fd)
		d.fd = -1
	}
}

func (d dirHandle) statFile(name string) (int64, bool, error) {
	var st unix.Stat_t
	err := ignoringEINTR(func() error {
		return unix.Fstatat(d.fd, name, &st, unix.AT_SYMLINK_NOFOLLOW)
	})
	if err != nil {
		if errors.Is(err, unix.ENOENT) {
			return 0, false, nil
		}
		return 0, false, err
	}
	return st.Size, true, nil
}

// openReadNoAtime opens an immutable blob via openat + O_NOATIME (no VFS prefix walk, no atime write amplification).
func (d dirHandle) openReadNoAtime(name string) (*os.File, int64, error) {
	var fd int
	err := ignoringEINTR(func() error {
		var e error
		fd, e = unix.Openat(d.fd, name, unix.O_RDONLY|unix.O_NOATIME|unix.O_CLOEXEC, 0)
		return e
	})
	if errors.Is(err, unix.EPERM) {
		err = ignoringEINTR(func() error {
			var e error
			fd, e = unix.Openat(d.fd, name, unix.O_RDONLY|unix.O_CLOEXEC, 0)
			return e
		})
	}
	if err != nil {
		if errors.Is(err, unix.ENOENT) {
			return nil, 0, os.ErrNotExist
		}
		return nil, 0, err
	}
	var st unix.Stat_t
	if err := ignoringEINTR(func() error { return unix.Fstat(fd, &st) }); err != nil {
		_ = unix.Close(fd)
		return nil, 0, err
	}
	return os.NewFile(uintptr(fd), name), st.Size, nil
}

// openStagingExcl atomically creates a fresh temporary staging file (O_CREAT|O_EXCL, zero collision risk).
func (d dirHandle) openStagingExcl(name string) (*os.File, error) {
	var fd int
	err := ignoringEINTR(func() error {
		var e error
		fd, e = unix.Openat(d.fd, name, unix.O_RDWR|unix.O_CREAT|unix.O_EXCL|unix.O_CLOEXEC, 0o600)
		return e
	})
	if err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(fd), name), nil
}

// openStagingTrunc opens or creates a staging file truncated to 0 bytes (offset 0 start).
func (d dirHandle) openStagingTrunc(name string) (*os.File, error) {
	var fd int
	err := ignoringEINTR(func() error {
		var e error
		fd, e = unix.Openat(d.fd, name, unix.O_RDWR|unix.O_CREAT|unix.O_TRUNC|unix.O_CLOEXEC, 0o600)
		return e
	})
	if err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(fd), name), nil
}

// openStagingExisting opens an existing resumable .part file WITHOUT O_CREAT so missing files fail cleanly
// instead of creating a 0-byte sparse hole.
func (d dirHandle) openStagingExisting(name string) (*os.File, int64, error) {
	var fd int
	err := ignoringEINTR(func() error {
		var e error
		fd, e = unix.Openat(d.fd, name, unix.O_RDWR|unix.O_CLOEXEC, 0)
		return e
	})
	if err != nil {
		if errors.Is(err, unix.ENOENT) {
			return nil, 0, os.ErrNotExist
		}
		return nil, 0, err
	}
	var st unix.Stat_t
	if err := ignoringEINTR(func() error { return unix.Fstat(fd, &st) }); err != nil {
		_ = unix.Close(fd)
		return nil, 0, err
	}
	return os.NewFile(uintptr(fd), name), st.Size, nil
}

// unlink removes name from dir and returns removed=true iff this call actually unlinked the entry (false on ENOENT).
func (d dirHandle) unlink(name string) (bool, error) {
	err := ignoringEINTR(func() error { return unix.Unlinkat(d.fd, name, 0) })
	if err == nil {
		return true, nil
	}
	if errors.Is(err, unix.ENOENT) {
		return false, nil
	}
	return false, err
}

func (d dirHandle) sync() error {
	return ignoringEINTR(func() error { return unix.Fsync(d.fd) })
}

// scanSizes sums regular-file sizes in dir unsorted via openat(".") + fstatat (zero sort, zero path/FileInfo allocs).
func (d dirHandle) scanSizes() (int64, error) {
	var dupFD int
	err := ignoringEINTR(func() error {
		var e error
		dupFD, e = unix.Openat(d.fd, ".", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
		return e
	})
	if err != nil {
		return 0, err
	}
	dirFile := os.NewFile(uintptr(dupFD), d.path)
	defer dirFile.Close()

	names, err := dirFile.Readdirnames(-1)
	if err != nil {
		return 0, err
	}
	var sum int64
	var st unix.Stat_t
	for _, name := range names {
		if err := unix.Fstatat(d.fd, name, &st, unix.AT_SYMLINK_NOFOLLOW); err == nil {
			if (st.Mode & unix.S_IFMT) == unix.S_IFREG {
				sum += st.Size
			}
		}
	}
	return sum, nil
}

// renameNoReplace atomically publishes a staging file into a shard dir without ever clobbering an existing blob.
func renameNoReplace(srcDir dirHandle, srcName string, dstDir dirHandle, dstName string) (bool, error) {
	err := ignoringEINTR(func() error {
		return unix.Renameat2(srcDir.fd, srcName, dstDir.fd, dstName, unix.RENAME_NOREPLACE)
	})
	if err == nil {
		return false, nil
	}
	if errors.Is(err, unix.EEXIST) {
		return true, nil
	}
	// Atomic linkat+unlinkat fallback if filesystem lacks RENAME_NOREPLACE (zero TOCTOU).
	if errors.Is(err, unix.EINVAL) || errors.Is(err, unix.ENOSYS) || errors.Is(err, unix.EOPNOTSUPP) {
		linkErr := ignoringEINTR(func() error {
			return unix.Linkat(srcDir.fd, srcName, dstDir.fd, dstName, 0)
		})
		if errors.Is(linkErr, unix.EEXIST) {
			return true, nil
		}
		if linkErr != nil {
			return false, linkErr
		}
		_, _ = srcDir.unlink(srcName)
		return false, nil
	}
	return false, err
}

func isNoSpaceErr(err error) bool {
	return errors.Is(err, unix.ENOSPC) || errors.Is(err, unix.EDQUOT)
}

// preallocateKeepSize reserves contiguous extents via fallocate(FALLOC_FL_KEEP_SIZE) while keeping st_size accurate.
// Returns allocated=true if disk blocks were actually preallocated (used to avoid double-counting against statfs).
func preallocateKeepSize(f *os.File, size int64) (bool, error) {
	if size <= 0 {
		return false, nil
	}
	err := ignoringEINTR(func() error {
		return unix.Fallocate(int(f.Fd()), unix.FALLOC_FL_KEEP_SIZE, 0, size)
	})
	runtime.KeepAlive(f)
	if err == nil {
		return true, nil
	}
	if isNoSpaceErr(err) {
		return false, ErrQuotaExceeded
	}
	if errors.Is(err, unix.EOPNOTSUPP) || errors.Is(err, unix.ENOSYS) || errors.Is(err, unix.EINVAL) {
		return false, nil
	}
	return false, err
}

func fdatasyncFile(f *os.File) error {
	err := ignoringEINTR(func() error { return unix.Fdatasync(int(f.Fd())) })
	runtime.KeepAlive(f)
	return err
}

// syncFileRangeAsync initiates background kernel writeback on large video chunks to smooth out final fdatasync.
func syncFileRangeAsync(f *os.File, offset, length int64) {
	if length <= 0 {
		return
	}
	_ = unix.SyncFileRange(int(f.Fd()), offset, length, unix.SYNC_FILE_RANGE_WRITE)
	runtime.KeepAlive(f)
}

// syncFileRangeWaitAndDrop flushes a previously written large video chunk and evicts it from Linux page cache.
func syncFileRangeWaitAndDrop(f *os.File, offset, length int64) {
	if length <= 0 {
		return
	}
	fd := int(f.Fd())
	_ = ignoringEINTR(func() error {
		return unix.SyncFileRange(fd, offset, length, unix.SYNC_FILE_RANGE_WAIT_BEFORE|unix.SYNC_FILE_RANGE_WRITE|unix.SYNC_FILE_RANGE_WAIT_AFTER)
	})
	_ = unix.Fadvise(fd, offset, length, unix.FADV_DONTNEED)
	runtime.KeepAlive(f)
}

func fadviseSequential(f *os.File, offset, length int64) {
	_ = unix.Fadvise(int(f.Fd()), offset, length, unix.FADV_SEQUENTIAL)
	runtime.KeepAlive(f)
}

func fadviseDontNeed(f *os.File, offset, length int64) {
	_ = unix.Fadvise(int(f.Fd()), offset, length, unix.FADV_DONTNEED)
	runtime.KeepAlive(f)
}

func fstatFS(d dirHandle) (availBytes, totalBytes int64, err error) {
	var st unix.Statfs_t
	if err := ignoringEINTR(func() error { return unix.Fstatfs(d.fd, &st) }); err != nil {
		return 0, 0, err
	}
	unit := uint64(st.Frsize)
	if unit == 0 {
		unit = uint64(st.Bsize)
	}
	return int64(st.Bavail * unit), int64(st.Blocks * unit), nil
}
