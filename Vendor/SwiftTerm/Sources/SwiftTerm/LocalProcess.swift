//
//  LocalProcess.swift
//  
// This file contains the supporting infrastructure to run local processes that can be connected
// to a Termianl
//
//  Created by Miguel de Icaza on 4/5/20.
//
#if !os(iOS) && !os(Windows)
import Foundation
import Dispatch
#if canImport(Subprocess)
import Subprocess
import System
#endif

/// Delegate that is invoked by the ``LocalProcess`` class in response to various
/// process-related events.
public protocol LocalProcessDelegate: AnyObject {
    /// This method is invoked on the delegate when the process has exited
    /// - Parameter source: the local process that terminated
    /// - Parameter exitCode: the exit code returned by the process, or nil if this was an error caused during the IO reading/writing
    func processTerminated (_ source: LocalProcess, exitCode: Int32?)
    
    /// This method is invoked when data has been received from the local process that should be send to the terminal for processing.
    func dataReceived (slice: ArraySlice<UInt8>)

    /// This method should return the window size to report to the local process.
    func getWindowSize () -> winsize
}

/**
 * This class provides the capabilities to launch a local Unix process, and connect it to a `Terminal`
 * class or subclass.
 *
 * The `MacLocalTerminalView` is an example of this, it is a subclass of the
 * `MacTerminalView` NSView, and it connects that view to the local system, providing a complete
 * terminal emulator connected to running local commands.
 *
 * When you create an instance of `LocalProcess`, you provide a delegate that is used to notify
 * your application when data is received from the lcoal process, to request the desired window size
 * that you would like to give to the child process, and when the process terminates.
 *
 * Once you create this instance, you can start a child process by calling the `startProcess` method
 * which will start the process.   You can then send data to this underlying process using the
 * `send(data:)` method, and you will receive the output on the provided delegate with the
 * `dataReceived(slice:)` method.
 *
 * Received data is dispatched via the queue that you provide in the LocalProcess constructor, if none
 * is provided, this will default to `DispatchQueue.main`.  Generally, this is a good default, but if you
 * have your own main loop or a different dispatching system, you will need to pass your own (for example,
 * the `HeadlessTerminal` implementation in the test suite does this.
 *
 * The `terminate` call will send the `SIGTERM` signal to the child process.
 *
 * The `shellPid` property has the PID for the child process, and this can be used to send signals
 * to it using the `kill` API.
 *
 * The `childfd` property has the Unix file descriptor for the primary side of the created pseudo-terminal.
 *
 * This implementation uses swift-subprocess with openpty/login_tty for pseudo-terminal support.
 */
public class LocalProcess {
    let readSize = 128*1024
    
    /* The file descriptor used to communicate with the child process */
    public private(set) var childfd: Int32 = -1
    
    /* The PID of our subprocess */
    public private(set) var shellPid: pid_t = 0
    var debugIO = false
    
    /* number of sent requests */
    var sendCount = 0
    var total = 0

    weak var delegate: LocalProcessDelegate?
    
    // Queue used to send the data received from the local process
    var dispatchQueue: DispatchQueue
    
    // The queue we use to read, it feels more interactive if we
    // read here and then post to the main thread.   Otherwise it feels
    // chunky.
    var readQueue: DispatchQueue
    
    var io: DispatchIO?
    
    #if canImport(Subprocess)
    // Swift Subprocess related properties
    private var subprocessTask: Task<Void, Error>?
    private var masterFd: Int32 = -1
    private var slaveFd: Int32 = -1
    #endif
    
    /**
     * Initializes the LocalProcess runner and communication with the host happens via the provided
     * `LocalProcessDelegate` instance.
     * - Parameter delegate: the delegate that will receive events or request data from your application
     * - Parameter dispatchQueue: this is the queue that will be used to post data received from the
     * child process when calling the `send(dataReceived:)` delegate method.  If the value provided is `nil`,
     * then this will default to `DispatchQueue.main`
     */
    public init (delegate: LocalProcessDelegate, dispatchQueue: DispatchQueue? = nil)
    {
        self.delegate = delegate
        self.dispatchQueue = dispatchQueue ?? DispatchQueue.main
        self.readQueue = DispatchQueue(label: "sender")
    }
    
    /**
     * Sends the array slice to the local process using DispatchIO
     * - Parameter data: The range of bytes to send to the child process
     */
    public func send (data: ArraySlice<UInt8>)
    {
        guard running, childfd >= 0 else {
            return
        }
        let copy = sendCount
        sendCount += 1
        data.withUnsafeBytes { ptr in
            let ddata = DispatchData(bytes: ptr)
            let copyCount = ddata.count
            if debugIO {
                print ("[SEND-\(copy)] Queuing data to client: \(data) ")
            }

            let completed = { [weak self] (error: Int32) in
                guard let self else { return }
                self.total += copyCount
                if self.debugIO {
                    print ("[SEND-\(copy)] completed bytes=\(self.total)")
                }
                if error != 0 {
                    print ("Error writing data to the child, errno=\(error)")
                }
            }
#if os(macOS) && !canImport(Subprocess)
            // A standalone write can outlive the reader and still own the fd.
            // Retire reads and writes together before the final nonblocking drain.
            guard let stream, let io else { return }
            stream.drained.enter()
            io.write(offset: 0, data: ddata, queue: dispatchQueue) { [weak self] done, _, error in
                guard done else { return }
                defer { stream.drained.leave() }
                guard self?.stream === stream, error != ECANCELED else { return }
                completed(error)
            }
#else
            DispatchIO.write(toFileDescriptor: childfd, data: ddata,
                             runningHandlerOn: .global(qos: .userInitiated)) { _, error in completed(error) }
#endif
        }

    }
    
    /* Used to generate the next file name counter */
    var logFileCounter = 0
    
    #if canImport(Subprocess)
    // Create pseudo-terminal pair using openpty
    private func createPseudoTerminal() throws -> (master: Int32, slave: Int32) {
        var master: Int32 = -1
        var slave: Int32 = -1
        
        let result = openpty(&master, &slave, nil, nil, nil)
        guard result == 0 else {
            throw POSIXError(.init(rawValue: errno)!)
        }
        
        return (master: master, slave: slave)
    }
    
    // Set up login tty for the slave side
    private func setupLoginTty(slaveFd: Int32) throws {
        let result = login_tty(slaveFd)
        guard result == 0 else {
            throw POSIXError(.init(rawValue: errno)!)
        }
    }
    #endif

    func childStopped() {
        running = false
#if os(macOS)
        childMonitor?.cancel()
        childMonitor = nil
#endif
    }

    /* Total number of bytes read */
    var totalRead = 0
    func childProcessRead (done: Bool, data: DispatchData?, errno: Int32) {
        guard let data else {
            // Re-schedule the read on transient errors to keep the chain alive
            if !done, running {
                io?.read(offset: 0, length: readSize, queue: readQueue, ioHandler: childProcessRead)
            }
            return
        }
        if data.count == 0 {
            childfd = -1
            #if !os(macOS)
            if running { childStopped() }
            #endif
            // macOS process source owns exit notification and waitpid/reaping.
            return
        }
        let b = copyOutput(data)
        dispatchQueue.sync {
            delegate?.dataReceived(slice: b[...])
        }
        io?.read(offset: 0, length: readSize, queue: readQueue, ioHandler: childProcessRead)
    }

    private func copyOutput(_ data: DispatchData) -> [UInt8] {
        guard !data.isEmpty else { return [] }
        if debugIO {
            totalRead += data.count
            print ("[READ] count=\(data.count) received from host total=\(totalRead)")
        }
        var b: [UInt8] = Array.init(repeating: 0, count: data.count)
        b.withUnsafeMutableBufferPointer({ ptr in
            let _ = data.copyBytes(to: ptr)
            if let dir = loggingDir {
                let path = dir + "/log-\(logFileCounter)"
                do {
                    let dataCopy = Data (ptr)
                    try dataCopy.write(to: URL.init(fileURLWithPath: path))
                    logFileCounter += 1
                } catch {
                    // Ignore write error
                    print ("Got error while logging data dump to \(path): \(error)")
                }
            }
        })
        return b
    }

#if os(macOS)
    // Each run owns its master until DispatchIO and the final read release it.
    // On an explicit stop, closeOnDealloc also covers cancelled and replaced runs.
    private final class PTYStream {
        let master: FileHandle
        let drained = DispatchGroup()
        var reachedEOF = false // readQueue only

        init(fd: Int32) {
            master = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            drained.enter() // final read callback, including delivery to the delegate
            drained.enter() // DispatchIO relinquished the descriptor
        }

        func takeTail(limit: Int) -> [UInt8] {
            defer { try? master.close() }
            guard !reachedEOF else { return [] }
            return LocalProcess.readPTYTail(from: master.fileDescriptor, limit: limit)
        }
    }

    // Requires exclusive ownership after DispatchIO cleanup and final delivery.
    // FIONREAD can return zero on a readable Darwin PTY. Stop on EOF, EIO or
    // EAGAIN, with a fixed budget even if a descendant continues to write.
    static func readPTYTail(from fd: Int32, limit: Int) -> [UInt8] {
        guard fd >= 0, limit > 0 else { return [] }
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else { return [] }
        var bytes = [UInt8](repeating: 0, count: limit)
        let n = bytes.withUnsafeMutableBytes { buffer in
            var received = 0
            while received < buffer.count {
                let n = Darwin.read(fd, buffer.baseAddress?.advanced(by: received), buffer.count - received)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
                received += n
            }
            return received
        }
        bytes.removeLast(bytes.count - n)
        return bytes
    }

    private var stream: PTYStream?
    var childMonitor: DispatchSourceProcess?

    private func processTerminated(_ stream: PTYStream) {
        guard self.stream === stream, shellPid > 0 else { return }
        let pid = shellPid
        shellPid = 0
        childfd = -1
        childMonitor?.cancel()
        childMonitor = nil
        io?.close(flags: .stop)
        io = nil

        // Never wait on the delivery queue: the last read may be synchronously
        // delivering there. Reap only this exited child, even if a reconnect wins.
        stream.drained.notify(queue: readQueue) { [weak self, dispatchQueue, readSize] in
            let tail = stream.takeTail(limit: readSize)
            let exitCode = reapExitedPTY(pid)
            dispatchQueue.sync {
                guard let self, self.stream === stream else { return }
                if !tail.isEmpty { self.delegate?.dataReceived(slice: tail[...]) }
                guard self.stream === stream else { return }
                self.stream = nil
                self.childStopped()
                self.delegate?.processTerminated(self, exitCode: exitCode)
            }
        }
    }
#endif

    /// Indicates if the child process is currently running
    public private(set) var running: Bool = false
    
    /**
     * Launches a child process inside a pseudo-terminal
     * - Parameter executable: The executable to launch inside the pseudo terminal, defaults to /bin/bash
     * - Parameter args: an array of strings that is passed as the arguments to the underlying process
     * - Parameter environment: an array of environment variables to pass to the child process, if this is null, this picks a good set of defaults from `Terminal.getEnvironmentVariables`.
     * - Parameter execName: If provided, this is used as the Unix argv[0] parameter, otherwise, the executable is used as the args [0], this is used when the intent is to set a different process name than the file that backs it.
     */
    public func startProcess(executable: String = "/bin/bash", args: [String] = [], environment: [String]? = nil, execName: String? = nil, currentDirectory: String? = nil)
     {
        if running {
            return
        }
        
        #if canImport(Subprocess)
        startProcessWithSubprocess(executable: executable, args: args, environment: environment, execName: execName, currentDirectory: currentDirectory)
        #else
        startProcessWithForkpty(executable: executable, args: args, environment: environment, execName: execName, currentDirectory: currentDirectory)
        #endif
    }
    
    #if canImport(Subprocess)
    private func startProcessWithSubprocess(executable: String, args: [String], environment: [String]?, execName: String?, currentDirectory: String?) {
        do {
            var size = delegate?.getWindowSize () ?? winsize()
            
            // Create pseudo-terminal pair using openpty
            let (master, slave) = try createPseudoTerminal()
            self.masterFd = master
            self.slaveFd = slave
            self.childfd = master
            
            // Set window size on the master fd
            _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: master, windowSize: &size)
            
            // Prepare environment
            var env: [String: String] = [:]
            let envArray = environment ?? Terminal.getEnvironmentVariables(termName: "xterm-256color")
            for envVar in envArray {
                let components = envVar.split(separator: "=", maxSplits: 1)
                if components.count == 2 {
                    env[String(components[0])] = String(components[1])
                }
            }
            
            // Create FileDescriptor instances for swift-subprocess
            let slaveFileDescriptor = System.FileDescriptor(rawValue: slave)
            
            // Mark as running and set up I/O for reading from master fd first
            running = true
            // Capture FD values for cleanup handler to close them safely after DispatchIO is done
            let masterToClose = master
            let slaveToClose = slave
            io = DispatchIO(type: .stream, fileDescriptor: master, queue: dispatchQueue, cleanupHandler: { _ in
                // Close file descriptors after DispatchIO has finished with them
                // This prevents EV_VANISHED crash by ensuring proper cleanup order
                close(masterToClose)
                close(slaveToClose)
            })
            guard let io else {
                return
            }
            io.setLimit(lowWater: 1)
            io.setLimit(highWater: readSize)
            io.read(offset: 0, length: readSize, queue: readQueue, ioHandler: childProcessRead)
            
            // Start subprocess with swift-subprocess asynchronously
            Task {
                do {
                    // Start subprocess with swift-subprocess, using the slave side of the pty
                    // The subprocess will automatically handle the pseudo-terminal setup when using FileDescriptor I/O
                    var options = PlatformOptions()
                    options.preSpawnProcessConfigurator = { spawnAttr, fileAttr in
                        var flags: Int16 = 0
                        posix_spawnattr_getflags(&spawnAttr, &flags)
                        posix_spawnattr_setflags(&spawnAttr, flags | Int16(POSIX_SPAWN_SETSID))
                        
                    }
                    let result = try await Subprocess.run(
                        .name(executable),
                        arguments: Arguments(executablePathOverride: execName ?? executable, remainingValues: Array(args)),
                        environment: .custom(Dictionary(uniqueKeysWithValues: env.map { (Environment.Key(stringLiteral: $0.key), $0.value) })),
                        workingDirectory: currentDirectory.map { System.FilePath($0) },
                        platformOptions: options,
                        input: .fileDescriptor(slaveFileDescriptor, closeAfterSpawningProcess: true),
                        output: .fileDescriptor(slaveFileDescriptor, closeAfterSpawningProcess: false),
                        error: .fileDescriptor(slaveFileDescriptor, closeAfterSpawningProcess: false)
                    )
                    
                    // Process completed
                    await MainActor.run {
                        childStopped()
                        let exitCode: Int32?
                        switch result.terminationStatus {
                        case .exited(let code):
                            exitCode = code
                        default:
                            exitCode = nil
                        }
                        self.delegate?.processTerminated(self, exitCode: exitCode)
                    }

                } catch {
                    await MainActor.run {
                        childStopped()
                        self.delegate?.processTerminated(self, exitCode: nil)
                    }
                    print("Failed to start process with swift-subprocess: \(error)")
                }
            }
            
        } catch {
            childStopped()
            delegate?.processTerminated(self, exitCode: nil)
            print("Failed to create pseudo-terminal: \(error)")
        }
    }
    #endif
    
    private func startProcessWithForkpty(executable: String, args: [String], environment: [String]?, execName: String?, currentDirectory: String?) {
        var size = delegate?.getWindowSize () ?? winsize()
    
        var shellArgs = args
        if let firstArgName = execName {
            shellArgs.insert (firstArgName, at: 0)
        } else {
            shellArgs.insert(executable, at: 0)
        }
        
        var env: [String]
        if environment == nil {
            env = Terminal.getEnvironmentVariables(termName: "xterm-256color")
        } else {
            env = environment!
        }

        if let (shellPid, childfd) = PseudoTerminalHelpers.fork(andExec: executable, args: shellArgs, env: env, currentDirectory: currentDirectory, desiredWindowSize: &size) {
            running = true
            self.childfd = childfd
            self.shellPid = shellPid
#if os(macOS)
            let stream = PTYStream(fd: childfd)
            self.stream = stream
            let channel = DispatchIO(type: .stream, fileDescriptor: childfd, queue: readQueue) { _ in
                stream.drained.leave()
            }
            io = channel
            channel.setLimit(lowWater: 1)
            channel.setLimit(highWater: readSize)
            // One streaming read. Each non-final callback is part of the same request.
            channel.read(offset: 0, length: .max, queue: readQueue) { [weak self] done, data, error in
                defer { if done { stream.drained.leave() } }
                if done { stream.reachedEOF = error == 0 && data?.isEmpty == true }
                guard let self else { return }
                let bytes = data.map(self.copyOutput) ?? []
                self.dispatchQueue.sync {
                    guard self.stream === stream else { return }
                    if !bytes.isEmpty { self.delegate?.dataReceived(slice: bytes[...]) }
                    if done, self.stream === stream { self.childfd = -1 }
                }
            }

            let monitor = DispatchSource.makeProcessSource(identifier: shellPid, eventMask: .exit, queue: dispatchQueue)
            childMonitor = monitor
            monitor.setEventHandler { [weak self] in self?.processTerminated(stream) }
            monitor.activate()
#else
            // Capture FD value for cleanup handler to close it safely after DispatchIO is done
            let fdToClose = childfd
            io = DispatchIO(type: .stream, fileDescriptor: childfd, queue: dispatchQueue, cleanupHandler: { _ in
                // Close file descriptor after DispatchIO has finished with it
                // This prevents EV_VANISHED crash by ensuring proper cleanup order
                close(fdToClose)
            })
            guard let io else {
                return
            }
            io.setLimit(lowWater: 1)
            io.setLimit(highWater: readSize)
            io.read(offset: 0, length: readSize, queue: readQueue, ioHandler: childProcessRead)
#endif
        }
    }

    public func terminate()
    {
        #if os(macOS)
        stream = nil
        #endif
        #if canImport(Subprocess)
        if let task = subprocessTask {
            task.cancel()
            subprocessTask = nil
        }

        // Set FD markers to -1 (actual FDs are closed by DispatchIO cleanup handler)
        masterFd = -1
        slaveFd = -1
        #endif

        // Let the channel release its descriptor asynchronously. Closing it here
        // could race with DispatchIO and trigger EV_VANISHED.
        io?.close(flags: .stop)
        io = nil
        childfd = -1

        let retiringPID = running ? shellPid : 0
        childStopped()
        shellPid = 0
        #if os(macOS)
        if retiringPID > 0 { RetiringPTYProcess(pid: retiringPID).stop() }
        #else
        if retiringPID > 0 { kill(retiringPID, SIGTERM) }
        #endif
    }
    
    var loggingDir: String? = nil
    
    /**
     * Use this method to toggle the logging of data coming from the host, or pass nil to stop
     * - Parameter directory: location where the log files will be stored.
     */
    public func setHostLogging (directory: String?)
    {
        loggingDir = directory
    }
}
#endif

#if os(macOS)
// Called only after a process source reports .exit, off the delivery queue.
// A single WNOHANG can still return 0 here, leaving a zombie and a false success.
private func reapExitedPTY(_ pid: pid_t) -> Int32? {
    var status: Int32 = 0
    var result: pid_t
    repeat { result = waitpid(pid, &status, 0) } while result < 0 && errno == EINTR
    return result == pid ? status : nil
}

/// Owns a retired child until it has exited AND been reaped. A new shell never
/// shares this PID, source or escalation timer. Signals are scoped to its PTY group.
private final class RetiringPTYProcess {
    let pid: pid_t
    private let queue = DispatchQueue(label: "SwiftTerm.retiring-process")
    private var source: DispatchSourceProcess?
    private var escalation: DispatchWorkItem?
    init(pid: pid_t) { self.pid = pid }
    func stop() {
        queue.async { [self] in
            let monitor = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            source = monitor
            monitor.setEventHandler { [self] in
                _ = reapExitedPTY(pid)
                escalation?.cancel()
                escalation = nil
                source?.setEventHandler(handler: nil)
                source?.cancel()
                source = nil
            }
            monitor.resume()
            signal(SIGTERM)
            let killTask = DispatchWorkItem { [weak self] in
                guard let self, self.source != nil else { return }
                self.signal(SIGKILL)
            }
            escalation = killTask
            queue.asyncAfter(deadline: .now() + 0.25, execute: killTask)
        }
    }
    private func signal(_ value: Int32) {
        if getpgid(pid) == pid { _ = kill(-pid, value) }
        else { _ = kill(pid, value) }
    }
}
#endif
