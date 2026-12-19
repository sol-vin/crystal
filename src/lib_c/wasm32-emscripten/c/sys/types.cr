require "../stddef"
require "../stdint"

lib LibC
  alias BlkcntT = Int
  alias BlksizeT = Int
  alias ClockT = Int
  alias ClockidT = Int
  alias DevT = UInt
  alias GidT = UInt
  alias IdT = UInt
  alias InoT = ULongLong
  alias ModeT = UInt
  alias NlinkT = UInt
  alias OffT = LongLong
  alias PidT = Int
  alias PthreadKeyT = UInt

  union PthreadAttrTU
    __i : StaticArray(Int, 10)
    __vi : StaticArray(Int, 10)
    __s : StaticArray(ULong, 10)
  end

  struct PthreadAttrT
    __u : PthreadAttrTU
    _a_transferredcanvases : Char*
  end

  union PthreadCondTU
    __i : StaticArray(Int, 12)
    __vi : StaticArray(Int, 12)
    __p : StaticArray(Void*, 12)
  end

  struct PthreadCondT
    __u : PthreadCondTU
  end

  struct PthreadCondattrT
    __attr : UInt
  end

  union PthreadMutexTU
    __i : StaticArray(Int, 6)
    __vi : StaticArray(Int, 6)
    __p : StaticArray(Void*, 6)
  end

  struct PthreadMutexT
    __u : PthreadMutexTU
  end

  struct PthreadMutexattrT
    __attr : UInt
  end

  type PthreadT = Void*
  alias SSizeT = Long
  alias SusecondsT = Int
  alias TimeT = LongLong
  alias UidT = UInt
end
