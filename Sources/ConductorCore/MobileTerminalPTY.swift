import Darwin
import Foundation

/// Accessed only under the owning grant's lock. The kernel's PTY buffers
/// apply backpressure while the phone isn't reading.
final class MobileTerminalPTY {
    let id = UUID()
    let pid: pid_t
    private let master: Int32
    private let device: dev_t

    enum Failure: Error { case unavailable }

    init(home: URL, size: winsize) throws {
        let user = NSUserName()
        let shell = "/bin/zsh"
        let args = [shell, "-f", "-i"]
        let env = ["HOME=\(home.path)", "USER=\(user)", "LOGNAME=\(user)", "SHELL=\(shell)",
                   "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8", "TERM=xterm-256color"]
        var argv = args.map { strdup($0) } + [nil]
        var envp = env.map { strdup($0) } + [nil]
        defer { for entry in argv + envp { free(entry) } }
        guard getuid() == geteuid(), getgid() == getegid(),
              !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else {
            throw Failure.unavailable
        }

        var master: Int32 = -1
        let name = UnsafeMutablePointer<CChar>.allocate(capacity: Int(PATH_MAX))
        defer { name.deallocate() }
        var size = size
        let limit = getdtablesize()
        // Darwin needs login_tty (performed by forkpty) to acquire a controlling
        // terminal. Prepare every string and pointer before forking. The child
        // must not allocate, unwind, log, or run any Foundation code.
        let child = home.path.withCString { directory in
            shell.withCString { executable in
                argv.withUnsafeMutableBufferPointer { args in
                    envp.withUnsafeMutableBufferPointer { env in
                        let arguments = args.baseAddress!
                        let environment = env.baseAddress!
                        let child = forkpty(&master, name, nil, &size)
                        if child == 0 {
                            var fd: Int32 = 3
                            while fd < limit {
                                close(fd)
                                fd &+= 1
                            }
                            if !restoreTerminalSignals() { _exit(127) }
                            if chdir(directory) == 0 {
                                execve(executable, arguments, environment)
                            }
                            _exit(127)
                        }
                        return child
                    }
                }
            }
        }
        guard child > 0 else { throw Failure.unavailable }
        var info = stat()
        guard stat(name, &info) == 0,
              fcntl(master, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(master, F_SETFL, O_NONBLOCK) == 0 else {
            kill(child, SIGKILL)
            close(master)
            while waitpid(child, nil, 0) < 0 && errno == EINTR {}
            throw Failure.unavailable
        }
        self.master = master
        self.device = info.st_rdev
        pid = child
    }

    func resize(_ size: winsize) throws {
        var size = size
        guard ioctl(master, TIOCSWINSZ, &size) == 0 else { throw Failure.unavailable }
    }

    func send(_ data: Data) throws {
        let written = data.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
        // A short write has ambiguous effects. End this shell, never retry.
        guard written == data.count else { throw Failure.unavailable }
    }

    func receive() -> (Data, Bool) {
        var bytes = [UInt8](repeating: 0, count: 16384)
        let count = read(master, &bytes, bytes.count)
        if count < 0, errno == EAGAIN || errno == EINTR { return (Data(), false) }
        if count <= 0 { return (Data(), true) }
        return (Data(bytes.prefix(count)), false)
    }

    // A full buffer may be a partial result. Grow to the kernel's process
    // limit, bounded even if jobs keep appearing during teardown.
    private func jobs(matching type: UInt32, value: UInt32) -> [pid_t] {
        let stride = MemoryLayout<pid_t>.stride
        var capacity = 64
        var limit: Int32 = 0
        var length = MemoryLayout.size(ofValue: limit)
        if sysctlbyname("kern.maxproc", &limit, &length, nil, 0) != 0 || limit <= 0 {
            limit = 99999 // Darwin PID_MAX
        }
        while true {
            var jobs = [pid_t](repeating: 0, count: capacity)
            let size = Int32(capacity * stride)
            var bytes: Int32
            repeat {
                bytes = proc_listpids(type, value, &jobs, size)
            } while bytes < 0 && errno == EINTR
            guard bytes > 0 else { return [] }
            if bytes < size || capacity >= limit {
                return Array(jobs.prefix(Int(bytes) / stride))
            }
            capacity = min(capacity * 2, Int(limit))
        }
    }

    deinit {
        // Job control can place foreground and background jobs in groups
        // distinct from the shell. Check session membership before signaling.
        // Keep the leader unreaped until all signal attempts have finished.
        let foreground = tcgetpgrp(master)
        if foreground > 1, getsid(foreground) == pid { kill(-foreground, SIGKILL) }
        var attached = jobs(matching: UInt32(PROC_TTY_ONLY), value: UInt32(bitPattern: device))
        if attached.isEmpty {
            // If the tty lookup fails, limit fallback to the shell's own
            // children. Never sweep arbitrary processes on the machine.
            attached = jobs(matching: UInt32(PROC_PPID_ONLY), value: UInt32(pid))
        }
        for job in attached where job > 1 && job != pid && getsid(job) == pid {
            kill(job, SIGKILL)
        }
        kill(-pid, SIGKILL)
        kill(pid, SIGKILL)
        close(master)
        let child = pid
        DispatchQueue.global().async {
            while waitpid(child, nil, 0) < 0 && errno == EINTR {}
        }
    }
}

/// Only async-signal-safe operations are allowed between forkpty and exec.
/// Ignored signals (including DaemonRuntime's INT and TERM) survive exec.
/// Restore dispositions before unblocking delivery.
@inline(__always)
func restoreTerminalSignals() -> Bool {
    var disposition = sigaction()
    disposition.__sigaction_u.__sa_handler = SIG_DFL
    sigemptyset(&disposition.sa_mask)
    var number: Int32 = 1
    while number < NSIG {
        if number != SIGKILL && number != SIGSTOP &&
            sigaction(number, &disposition, nil) != 0 { return false }
        number &+= 1
    }
    var mask = sigset_t()
    sigemptyset(&mask)
    return sigprocmask(SIG_SETMASK, &mask, nil) == 0
}
