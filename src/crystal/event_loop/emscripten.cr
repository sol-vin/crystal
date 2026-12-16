require "./timers"
{% unless flag?(:without_mt) %}
  require "./lock"
{% end %}

# :nodoc:
class Crystal::EventLoop::Emscripten < Crystal::EventLoop
  struct Event
    enum Type
      Sleep
      SelectTimeout
      Timeout
      Resume
    end

    getter type : Type
    getter fiber : Fiber
    getter! wake_at : Time::Instant
    getter? timed_out : Bool = false
    property cancelation_token : Fiber::CancelationToken = Fiber::CancelationToken.unarmed
    property timeout_select_action : Channel::TimeoutAction?

    include PointerPairingHeap::Node

    def initialize(@type : Type, @fiber : Fiber, timeout : Time::Span? = nil)
      if timeout
        @wake_at = Crystal::System::Time.instant + timeout
      end
    end

    def wake_at=(@wake_at : Time::Instant?)
    end

    def timed_out! : Bool
      @timed_out = true
    end

    def heap_compare(other : Pointer(self)) : Bool
      wake_at < other.value.wake_at
    end
  end

  class FiberEvent
    include Crystal::EventLoop::Event

    def initialize(type : Event::Type, fiber : Fiber)
      @event = Event.new(type, fiber)
    end

    def add(timeout : Time::Span, timeout_select_action : Channel::TimeoutAction? = nil) : Nil
      @event.wake_at = Crystal::System::Time.instant + timeout
      @event.timeout_select_action = timeout_select_action
      EventLoop.current.as(Emscripten).add_timer(pointerof(@event))
    end

    def delete : Nil
      return unless @event.wake_at?

      EventLoop.current.as(Emscripten).delete_timer(pointerof(@event))
      clear
    end

    def free : Nil
      delete
    end

    def clear : Nil
      @event.wake_at = nil
    end
  end

  def self.default_file_blocking? : Bool
    true
  end

  def self.default_socket_blocking? : Bool
    false
  end

  @timers_lock = SpinLock.new
  @timers = Timers(Event).new

  {% unless flag?(:without_mt) %}
    include EventLoop::Lock
  {% end %}

  def initialize(parallelism : Int32)
  end

  def close : Nil
  end

  protected def add_timer(event : Pointer(Event)) : Nil
    @timers_lock.sync { @timers.add(event) }
  end

  protected def delete_timer(event : Pointer(Event)) : Nil
    @timers_lock.sync { @timers.delete(event) }
  end

  def run(blocking : Bool) : Bool
    has_events = false
    system_run(blocking) do |fiber|
      has_events = true
      fiber.enqueue
    end
    has_events || !@timers_lock.sync { @timers.empty? }
  end

  {% unless flag?(:without_mt) %}
    def run(blocking : Bool, & : Fiber ->) : Nil
      system_run(blocking) { |fiber| yield fiber }
    end

    def interrupt? : Bool
      false
    end
  {% end %}

  private def system_run(blocking : Bool, & : Fiber ->) : Nil
    {% unless flag?(:wasm_side_module) && flag?(:without_mt) %}
      if blocking
        if next_wake = @timers_lock.sync { @timers.next_ready? }
          now = Crystal::System::Time.instant
          if next_wake > now
            System::Thread.sleep(next_wake - now)
          end
        end
      end
    {% end %}

    loop do
      event = @timers_lock.sync do
        ready : Pointer(Event)? = nil
        @timers.dequeue_ready do |ev|
          ready = ev
          break
        end
        ready
      end
      break unless event

      fiber = event.value.fiber
      case event.value.type
      in .select_timeout?
        next unless select_action = event.value.timeout_select_action
        next unless select_action.time_expired?
        event.value.wake_at = nil
      in .timeout?
        next unless fiber.try_cancel?(event.value.cancelation_token)
        event.value.timed_out!
        event.value.wake_at = nil
      in .sleep?, .resume?
        event.value.timed_out!
        event.value.wake_at = nil
      end

      yield fiber
    end
  end

  def interrupt : Nil
  end

  private def other_live_fibers? : Bool
    current = Fiber.current?
    found = false
    Fiber.unsafe_each do |fiber|
      if fiber != current && !fiber.dead?
        found = true
        break
      end
    end
    found
  end

  def sleep(duration : ::Time::Span) : Nil
    if !other_live_fibers? && @timers_lock.sync { @timers.empty? }
      System::Thread.sleep(duration) if duration > ::Time::Span.zero
      return
    end

    event = Event.new(:sleep, Fiber.current, timeout: duration)
    add_timer(pointerof(event))
    begin
      Fiber.suspend
    ensure
      delete_timer(pointerof(event)) unless event.timed_out?
    end
  end

  def timeout(deadline : ::Time::Instant, token : Fiber::CancelationToken) : Bool
    if !other_live_fibers? && @timers_lock.sync { @timers.empty? }
      now = Crystal::System::Time.instant
      System::Thread.sleep(deadline - now) if deadline > now
      return Fiber.current.try_cancel?(token)
    end

    # Allocate *event* on the GC heap as it may outlive this stack frame if canceled
    event = Pointer(Event).malloc
    event.value = Event.new(:timeout, Fiber.current)
    event.value.wake_at = deadline
    event.value.cancelation_token = token
    add_timer(event)
    begin
      Fiber.suspend
    ensure
      delete_timer(event) unless event.value.timed_out?
    end
    event.value.timed_out?
  end

  def create_resume_event(fiber : Fiber) : Crystal::EventLoop::Event
    FiberEvent.new(:resume, fiber)
  end

  def create_timeout_event(fiber : Fiber) : Crystal::EventLoop::Event
    FiberEvent.new(:select_timeout, fiber)
  end

  def pipe(read_blocking : Bool?, write_blocking : Bool?) : {IO::FileDescriptor, IO::FileDescriptor}
    r, w = System::FileDescriptor.system_pipe
    System::FileDescriptor.set_blocking(r, false) if read_blocking == false
    System::FileDescriptor.set_blocking(w, false) if write_blocking == false
    {
      IO::FileDescriptor.new(handle: r),
      IO::FileDescriptor.new(handle: w),
    }
  end

  def open(path : String, flags : Int32, permissions : File::Permissions, blocking : Bool?) : {System::FileDescriptor::Handle, Bool} | Errno | WinError
    fd = LibC.open(path.check_no_null_byte, flags, permissions)
    return Errno.value if fd == -1

    {fd, true}
  end

  def read(file_descriptor : Crystal::System::FileDescriptor, slice : Bytes) : Int32
    evented_read(file_descriptor, "Error reading file_descriptor") do
      LibC.read(file_descriptor.fd, slice, slice.size).tap do |return_code|
        if return_code == -1 && Errno.value == Errno::EBADF
          raise IO::Error.new "File not open for reading", target: file_descriptor
        end
      end
    end
  end

  def pread(file_descriptor : System::FileDescriptor, slice : Bytes, offset : Int64) : Int32
    evented_read(file_descriptor, "Error reading file_descriptor") do
      LibC.pread(file_descriptor.fd, slice, slice.size, offset)
    end
  end

  def wait_readable(file_descriptor : Crystal::System::FileDescriptor) : Nil
    raise IO::TimeoutError.new("Read timed out")
  end

  def write(file_descriptor : Crystal::System::FileDescriptor, slice : Bytes) : Int32
    evented_write(file_descriptor, "Error writing file_descriptor") do
      LibC.write(file_descriptor.fd, slice, slice.size).tap do |return_code|
        if return_code == -1 && Errno.value == Errno::EBADF
          raise IO::Error.new "File not open for writing", target: file_descriptor
        end
      end
    end
  end

  def wait_writable(file_descriptor : Crystal::System::FileDescriptor) : Nil
    raise IO::TimeoutError.new("Write timed out")
  end

  def reopened(file_descriptor : Crystal::System::FileDescriptor) : Nil
  end

  def shutdown(file_descriptor : Crystal::System::FileDescriptor) : Nil
  end

  def close(file_descriptor : Crystal::System::FileDescriptor) : Nil
    file_descriptor.file_descriptor_close
  end

  def socket(family : ::Socket::Family, type : ::Socket::Type, protocol : ::Socket::Protocol, blocking : Bool | ::Nil) : {::Socket::Handle, Bool}
    raise NotImplementedError.new("Crystal::EventLoop::Emscripten#socket")
  end

  def socketpair(type : ::Socket::Type, protocol : ::Socket::Protocol) : Tuple({::Socket::Handle, ::Socket::Handle}, Bool)
    raise NotImplementedError.new("Crystal::EventLoop::Emscripten#socketpair")
  end

  def read(socket : ::Socket, slice : Bytes) : Int32
    evented_read(socket, "Error reading socket") do
      LibC.recv(socket.fd, slice, slice.size, 0).to_i32
    end
  end

  def wait_readable(socket : ::Socket) : Nil
    raise IO::TimeoutError.new("Read timed out")
  end

  def write(socket : ::Socket, slice : Bytes) : Int32
    evented_write(socket, "Error writing to socket") do
      LibC.send(socket.fd, slice, slice.size, 0)
    end
  end

  def wait_writable(socket : ::Socket) : Nil
    raise IO::TimeoutError.new("Write timed out")
  end

  def receive_from(socket : ::Socket, slice : Bytes) : Tuple(Int32, ::Socket::Address)
    raise NotImplementedError.new("Crystal::EventLoop::Emscripten#receive_from")
  end

  def send_to(socket : ::Socket, slice : Bytes, address : ::Socket::Address) : Int32
    raise NotImplementedError.new("Crystal::EventLoop::Emscripten#send_to")
  end

  def connect(socket : ::Socket, address : ::Socket::Addrinfo | ::Socket::Address, timeout : ::Time::Span | ::Nil) : IO::Error?
    raise NotImplementedError.new("Crystal::EventLoop::Emscripten#connect")
  end

  def accept(socket : ::Socket) : {::Socket::Handle, Bool}?
    raise NotImplementedError.new("Crystal::EventLoop::Emscripten#accept")
  end

  def sendfile(socket : ::Socket, fd : System::FileDescriptor::Handle, offset : Int64, count : Int64, flags : Int32) : Int64 | Errno | WinError
    raise NotImplementedError.new("Crystal::EventLoop::Emscripten#sendfile")
  end

  def shutdown(socket : ::Socket) : Nil
  end

  def close(socket : ::Socket) : Nil
    socket.socket_close
  end

  private def evented_read(target, errno_msg : String, &) : Int32
    loop do
      bytes_read = yield
      if bytes_read != -1
        return bytes_read.to_i32
      end

      if Errno.value == Errno::EINTR
        next
      else
        raise IO::Error.from_errno(errno_msg, target: target)
      end
    end
  end

  private def evented_write(target, errno_msg : String, &) : Int32
    loop do
      bytes_written = yield
      if bytes_written != -1
        return bytes_written.to_i32
      end

      if Errno.value == Errno::EINTR
        next
      else
        raise IO::Error.from_errno(errno_msg, target: target)
      end
    end
  end
end
