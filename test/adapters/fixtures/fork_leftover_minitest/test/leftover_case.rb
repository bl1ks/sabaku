# frozen_string_literal: true

require "minitest/autorun"
require "leftover"

class LeftoverTest < Minitest::Test
  def test_leaves_a_background_process
    heartbeat = ENV.fetch("SABAKU_HEARTBEAT")
    pid_file = ENV.fetch("SABAKU_LEFTOVER_PID")
    pid = Process.spawn(RbConfig.ruby, "-e",
                        "loop { File.write(ARGV[0], Time.now.to_f.to_s); sleep 0.1 }",
                        heartbeat)
    File.write(pid_file, pid.to_s)
    sleep 5
  end
end
