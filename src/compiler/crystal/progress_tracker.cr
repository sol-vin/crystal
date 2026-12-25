module Crystal
  class ProgressTracker
    # FIXME: This assumption is not always true
    STAGES        = 14
    STAGE_PADDING = 34

    property? stats = false
    property? progress = false

    getter current_stage = 1
    getter current_stage_name : String?
    getter stage_progress = 0
    getter stage_progress_total : Int32?
    property on_stage : Proc(Int32, Int32, String, Float64, Float64, Nil)? = nil

    def stage(name, &)
      @current_stage_name = name

      print_stats
      print_progress
      if cb = @on_stage
        heap_mb = GC.stats.heap_size / 1024.0 / 1024.0
        cb.call(@current_stage, STAGES, name, -1.0, heap_mb)
      end

      time_start = Time.instant
      retval = yield
      time_taken = time_start.elapsed

      print_stats(time_taken)
      print_progress
      if cb = @on_stage
        heap_mb = GC.stats.heap_size / 1024.0 / 1024.0
        cb.call(@current_stage, STAGES, name, time_taken.total_milliseconds, heap_mb)
      end

      @current_stage += 1
      @stage_progress = 0
      @stage_progress_total = nil

      retval
    end

    def clear
      return unless @progress
      print " " * (STAGE_PADDING + 5)
      print "\r"
      STDOUT.flush
    end

    def print_stats(time_taken = nil)
      return unless @stats

      justified_name = "#{current_stage_name}:".ljust(STAGE_PADDING)
      if time_taken
        memory_usage_mb = GC.stats.heap_size / 1024.0 / 1024.0
        memory_usage_str = " (%7.2fMB)" % {memory_usage_mb}
        puts "#{justified_name} #{time_taken}#{memory_usage_str}"
      else
        print "#{justified_name}\r" unless @progress
      end
    end

    def print_progress
      return unless @progress

      if stage_progress_total = @stage_progress_total
        progress = " [#{@stage_progress}/#{stage_progress_total}]"
      end

      stage_name = @current_stage_name.try(&.ljust(STAGE_PADDING))
      print "[#{@current_stage}/#{STAGES}]#{progress} #{stage_name}\r"
      STDOUT.flush
    end

    def stage_progress=(@stage_progress)
      print_progress
    end

    def stage_progress_total=(@stage_progress_total)
      print_progress
    end
  end
end
