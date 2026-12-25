require "c/unistd"

module Crystal::System::Random
  def self.random_bytes(buffer : Bytes) : Nil
    # POSIX limits a single getentropy(3) call to 256 bytes.
    while buffer.size > 0
      chunk = buffer.size.clamp(..256)
      if LibC.getentropy(buffer, chunk) != 0
        raise RuntimeError.from_errno("getentropy")
      end
      buffer += chunk
    end
  end

  def self.next_u : UInt8
    buffer = uninitialized UInt8
    random_bytes(pointerof(buffer).to_slice(1))
    buffer
  end
end
