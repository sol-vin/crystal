require "./user"

module Crystal::System::Path
  def self.home : String
    if home_path = ENV["HOME"]?.presence
      home_path
    else
      {% if flag?(:android) %}
        if pkg = Crystal::System::Dir.android_package_name
          {"/data/user/0/#{pkg}/files", "/data/data/#{pkg}/files"}.each do |cand|
            return cand if LibC.access(cand, LibC::R_OK | LibC::W_OK) == 0
          end
        end
      {% end %}

      id = LibC.getuid

      pwd = uninitialized LibC::Passwd
      pwd_pointer = Pointer(LibC::Passwd).null
      ret = LibC::Int.new(0)
      System.retry_with_buffer("getpwuid_r", User::GETPW_R_SIZE_MAX) do |buf|
        ret = LibC.getpwuid_r(id, pointerof(pwd), buf, buf.size, pointerof(pwd_pointer)).tap do
          # It's not necessary to check success with `ret == 0` because `pwd_pointer` will be NULL on failure
          if pwd_pointer
            dir_str = String.new(pwd.pw_dir)
            {% if flag?(:android) %}
              # Bionic synthesizes `pw_dir = "/data"` (`0771 system:system`) for app UIDs
              if dir_str == "/data" && LibC.access(dir_str, LibC::R_OK | LibC::W_OK) != 0
                return Crystal::System::Dir.tempdir
              end
            {% end %}
            return dir_str
          end
        end
      end

      raise RuntimeError.from_os_error("getpwuid_r", Errno.new(ret))
    end
  end
end
