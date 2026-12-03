# frozen_string_literal: true

require_relative "../test_helper"

class TestBotShutdown < Minitest::Test
  # Structural regression: trap handlers must not invoke any code that
  # acquires a Mutex (logger, scheduler.stop, slack&.stop). Doing so
  # raises ThreadError ("can't be called from trap context") on a real
  # SIGTERM and crashes the pod.
  def test_run_production_traps_only_signal_a_queue
    src = File.read(File.expand_path("../../lib/ezclaw/bot.rb", __dir__))

    # Pull out everything between "def run_production" and the next "end\n    end"
    rp_match = src.match(/def run_production\b(.*?)^    end\b/m)
    assert rp_match, "run_production method not found in bot.rb"
    body = rp_match[1]

    # Each trap("INT"|"TERM") block must contain ONLY a Queue#<< call.
    trap_blocks = body.scan(/trap\(["'](?:INT|TERM)["']\)\s*\{([^}]+)\}|trap\(["'](?:INT|TERM)["']\)\s*do(.+?)end/m)
    refute_empty trap_blocks, "expected trap('INT'|'TERM') blocks in run_production"

    trap_blocks.flatten.compact.each do |block_body|
      refute_match(/@logger\./, block_body,
        "trap handler must NOT call @logger.* (mutex acquisition is unsafe in trap context)")
      refute_match(/scheduler\./, block_body,
        "trap handler must NOT call scheduler.* (rufus-scheduler.stop uses mutexes)")
      refute_match(/slack[?&]*\./, block_body,
        "trap handler must NOT call slack.* (slack-ruby-client cleanup uses mutexes)")
      refute_match(/exit\(/, block_body,
        "trap handler must NOT call exit; let the main thread do it after cleanup")
    end

    # The fix uses a Queue and pops from it in the main thread.
    assert_match(/Queue\.new/, body, "fix should create a Queue for trap signaling")
    assert_match(/\.pop\b/, body, "main thread should .pop from the shutdown queue")
  end

  # Functional check: a Queue trap handler can be invoked from a real signal
  # without raising ThreadError. We use SIGUSR2 (not INT/TERM) so the test
  # process doesn't actually shut down.
  def test_queue_push_in_trap_handler_is_signal_safe
    q = Queue.new
    previous = trap("USR2") { q << :usr2 }
    begin
      Process.kill("USR2", Process.pid)
      # Trap dispatch is asynchronous; poll briefly for the push.
      deadline = Time.now + 1.0
      sleep(0.01) while q.empty? && Time.now < deadline
      refute_empty q, "trap handler did not push within 1s"
      assert_equal :usr2, q.pop
    ensure
      trap("USR2", previous)
    end
  end
end

class TestBotLLMConfig < Minitest::Test
  FIXTURE = File.expand_path("../fixtures/bot", __dir__)

  def setup
    @prev_key = ENV["OPENROUTER_API_KEY"]
    ENV["OPENROUTER_API_KEY"] = "test-key"
    @tmp = Dir.mktmpdir
    @bot_dir = File.join(@tmp, "bot")
    FileUtils.cp_r(FIXTURE, @bot_dir)
    # Loading the fixture tools here would define FixtureGreet first, and
    # ToolRegistry#load_directory only registers newly defined classes, which
    # breaks TestToolRegistry#test_load_from_directory when it runs later.
    FileUtils.rm_rf(File.join(@bot_dir, "tools"))
  end

  def teardown
    ENV["OPENROUTER_API_KEY"] = @prev_key
    FileUtils.remove_entry(@tmp)
  end

  def build_bot(llm_extra)
    path = File.join(@bot_dir, "config.yaml")
    File.write(path, File.read(path).sub("max_tokens: 1024", "max_tokens: 1024\n#{llm_extra}"))
    Ezclaw::Bot.new(bot_dir: @bot_dir, data_dir: File.join(@tmp, "data"))
  end

  def test_openrouter_reasoning_max_tokens_comes_from_config
    bot = build_bot("  reasoning_max_tokens: 512")
    assert_equal 512, bot.instance_variable_get(:@llm).instance_variable_get(:@reasoning_max_tokens)
  end
end
