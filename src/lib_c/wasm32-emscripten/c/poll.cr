lib LibC
  POLLIN    =    1
  POLLOUT   =    4
  POLLERR   =    8
  POLLHUP   =   16
  POLLRDHUP = 8192

  alias NfdsT = UInt

  struct Pollfd
    fd : Int
    events : Short
    revents : Short
  end

  fun poll(fds : Pollfd*, nfds : NfdsT, timeout : Int) : Int
end
