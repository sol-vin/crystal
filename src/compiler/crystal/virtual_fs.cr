require "compress/zip"
require "file_utils"

module Crystal
  # Embedded standard library virtual filesystem / cache materializer for `liblapis_compiler`.
  # Allows `liblapis_compiler.{dll,so,dylib}` to compile Crystal projects on any desktop or
  # Android device without an external `crystal` installation or `CRYSTAL_PATH` on disk.
  module VirtualFS
    @@embedded_zip : Bytes? = nil
    @@embedded_hash : String = "default"
    @@materialized_src_dir : String? = nil
    @@memory_files = Hash(String, String).new

    def self.register_embedded_stdlib(zip_bytes : Bytes, version_hash : String) : Nil
      @@embedded_zip = zip_bytes
      @@embedded_hash = version_hash
    end

    def self.put_memory_file(virtual_path : String, content : String) : Nil
      @@memory_files[virtual_path.gsub('\\', '/')] = content
    end

    def self.get_memory_file(virtual_path : String) : String?
      @@memory_files[virtual_path.gsub('\\', '/')]?
    end

    # Materializes the embedded compressed stdlib archive into `<cache_dir>/stdlib_vfs/<hash>/src`
    # once (<80ms on first launch, 0ms on subsequent runs via `.ready` stamp) and returns its path.
    def self.ensure_stdlib_dir(cache_root : String) : String?
      if existing = @@materialized_src_dir
        return existing if Dir.exists?(existing)
      end

      zip_slice = @@embedded_zip
      return nil unless zip_slice && zip_slice.size > 0

      base_dir = File.join(cache_root, "stdlib_vfs", @@embedded_hash)
      src_dir = File.join(base_dir, "src")
      stamp_file = File.join(base_dir, ".ready")

      if File.exists?(stamp_file) && Dir.exists?(src_dir)
        @@materialized_src_dir = src_dir
        return src_dir
      end

      FileUtils.mkdir_p(base_dir)
      io = IO::Memory.new(zip_slice)
      Compress::Zip::Reader.open(io) do |zip|
        zip.each_entry do |entry|
          next if entry.dir?
          rel = entry.filename.gsub('\\', '/').lstrip('/')
          next if rel.empty? || rel.includes?("..")
          dest = File.join(base_dir, rel)
          FileUtils.mkdir_p(File.dirname(dest))
          File.open(dest, "wb") do |out_f|
            IO.copy(entry.io, out_f)
          end
        end
      end

      File.write(stamp_file, @@embedded_hash)
      @@materialized_src_dir = src_dir
      src_dir
    end
  end
end
