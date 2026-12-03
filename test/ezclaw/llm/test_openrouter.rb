# frozen_string_literal: true

require_relative "../../test_helper"

class TestOpenRouter < Minitest::Test
  def setup
    ENV["OPENROUTER_API_KEY"] = "test-key"
    @adapter = Ezclaw::LLM::OpenRouter.new(model: "anthropic/claude-sonnet-4", max_tokens: 1024)
  end

  def teardown
    ENV.delete("OPENROUTER_API_KEY")
    super # webmock/minitest resets request counts in Minitest::Test#teardown
  end

  def test_chat_text_response
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .with(
        headers: { "Authorization" => "Bearer test-key", "Content-Type" => "application/json" }
      )
      .to_return(
        status: 200,
        body: JSON.generate({
          choices: [{ message: { role: "assistant", content: "Hello!" } }],
          usage: { prompt_tokens: 10, completion_tokens: 5 }
        }),
        headers: { "Content-Type" => "application/json" }
      )

    result = @adapter.chat(messages: [{ role: "user", content: "Hi" }])
    assert_equal "assistant", result[:role]
    assert_equal "Hello!", result[:content]
    assert_nil result[:tool_calls]
  end

  def test_parses_diagnostic_fields
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({
          id: "gen-abc123",
          choices: [{
            finish_reason: "length",
            message: { role: "assistant", content: "", reasoning: "x" * 4200 }
          }],
          usage: {
            prompt_tokens: 54916, completion_tokens: 8192,
            prompt_tokens_details: { cached_tokens: 52000 },
            completion_tokens_details: { reasoning_tokens: 8100 }
          }
        }),
        headers: { "Content-Type" => "application/json" }
      )

    result = @adapter.chat(messages: [{ role: "user", content: "Hi" }])

    assert_equal({ input: 54916, output: 8192, cached: 52000, reasoning: 8100 }, result[:usage])
    assert_equal "length", result[:finish_reason]
    assert_equal "gen-abc123", result[:id]
    assert_equal 4200, result[:reasoning_chars]
  end

  def test_diagnostic_fields_are_nil_when_absent
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({
          choices: [{ message: { role: "assistant", content: "ok" } }],
          usage: { prompt_tokens: 1, completion_tokens: 1 }
        }),
        headers: { "Content-Type" => "application/json" }
      )

    result = @adapter.chat(messages: [{ role: "user", content: "Hi" }])

    assert_equal({ input: 1, output: 1, cached: nil, reasoning: nil }, result[:usage])
    assert_nil result[:finish_reason]
    assert_nil result[:id]
    assert_nil result[:reasoning_chars]
  end

  def test_chat_with_tool_calls
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({
          choices: [{ message: {
            role: "assistant",
            content: nil,
            tool_calls: [{
              id: "call_123",
              type: "function",
              function: { name: "greet", arguments: '{"name":"Grant"}' }
            }]
          } }],
          usage: { prompt_tokens: 10, completion_tokens: 20 }
        }),
        headers: { "Content-Type" => "application/json" }
      )

    result = @adapter.chat(
      messages: [{ role: "user", content: "Greet Grant" }],
      tools: [{ name: "greet", description: "Greet", parameters: { type: "object", properties: { "name" => { type: "string" } }, required: ["name"] } }]
    )

    assert_equal 1, result[:tool_calls].length
    assert_equal "greet", result[:tool_calls][0][:name]
    assert_equal({ "name" => "Grant" }, result[:tool_calls][0][:arguments])
  end

  def test_sends_tools_in_openai_format
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({ choices: [{ message: { role: "assistant", content: "ok" } }], usage: { prompt_tokens: 1, completion_tokens: 1 } }),
        headers: { "Content-Type" => "application/json" }
      )

    @adapter.chat(
      messages: [{ role: "user", content: "test" }],
      tools: [{ name: "foo", description: "bar", parameters: { type: "object", properties: {} } }]
    )

    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions") { |req|
      body = JSON.parse(req.body)
      body["tools"]&.first&.dig("function", "name") == "foo"
    }
  end

  def test_converts_image_content_blocks_to_openai_vision_format
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({ choices: [{ message: { role: "assistant", content: "ok" } }], usage: { prompt_tokens: 1, completion_tokens: 1 } }),
        headers: { "Content-Type" => "application/json" }
      )

    @adapter.chat(messages: [
      { role: "user", content: [
        { type: "text", text: "what is this?" },
        { type: "image", media_type: "image/png", data: "QUJD" }
      ] }
    ])

    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions") { |req|
      body = JSON.parse(req.body)
      user = body["messages"].find { |m| m["role"] == "user" }
      content = user && user["content"]
      next false unless content.is_a?(Array)

      text_block = content.find { |c| c["type"] == "text" }
      image_block = content.find { |c| c["type"] == "image_url" }

      text_block && text_block["text"] == "what is this?" &&
        image_block &&
        image_block["image_url"] &&
        image_block["image_url"]["url"] == "data:image/png;base64,QUJD"
    }
  end

  def test_retries_on_server_error
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(status: 500, body: "Internal Server Error")
      .then
      .to_return(
        status: 200,
        body: JSON.generate({ choices: [{ message: { role: "assistant", content: "ok" } }], usage: { prompt_tokens: 1, completion_tokens: 1 } }),
        headers: { "Content-Type" => "application/json" }
      )

    result = @adapter.chat(messages: [{ role: "user", content: "test" }])
    assert_equal "ok", result[:content]
  end

  def test_raises_after_max_retries
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(status: 500, body: "fail").times(3)

    assert_raises(Ezclaw::LLM::APIError) do
      @adapter.chat(messages: [{ role: "user", content: "test" }])
    end
  end

  def test_does_not_retry_client_error
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(status: 400, body: "bad request")

    assert_raises(Ezclaw::LLM::APIError) do
      @adapter.chat(messages: [{ role: "user", content: "test" }])
    end
    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions", times: 1)
  end

  OK_BODY = JSON.generate({ choices: [{ message: { role: "assistant", content: "ok" } }], usage: { prompt_tokens: 1, completion_tokens: 1 } })

  # OpenRouter can answer 200 with only keep-alive whitespace when the
  # upstream dies mid-generation. Faraday's JSON middleware parses that to nil,
  # which used to crash parse_response with NoMethodError ('[]' for nil).
  def test_blank_200_body_is_retried
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(status: 200, body: "\n\n   \n", headers: { "Content-Type" => "application/json" })
      .then
      .to_return(status: 200, body: OK_BODY, headers: { "Content-Type" => "application/json" })

    result = @adapter.chat(messages: [{ role: "user", content: "test" }])
    assert_equal "ok", result[:content]
    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions", times: 2)
  end

  def test_null_message_raises_api_error_with_body_snippet
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({ id: "gen-x", choices: [{ message: nil, finish_reason: "error" }] }),
        headers: { "Content-Type" => "application/json" }
      )

    err = assert_raises(Ezclaw::LLM::APIError) do
      @adapter.chat(messages: [{ role: "user", content: "test" }])
    end
    assert err.transient?
    assert_match(/gen-x/, err.message)
    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions", times: 3)
  end

  # Upstream failures after the 200 header is sent arrive as an error object
  # in the body instead of choices.
  def test_error_object_in_200_body_is_retried
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({ error: { code: 502, message: "Provider returned error" } }),
        headers: { "Content-Type" => "application/json" }
      )
      .then
      .to_return(status: 200, body: OK_BODY, headers: { "Content-Type" => "application/json" })

    result = @adapter.chat(messages: [{ role: "user", content: "test" }])
    assert_equal "ok", result[:content]
  end

  # Reasoning shares max_tokens with the answer; without a cap Claude can spend
  # the whole budget thinking and return finish=length with no text.
  def test_reasoning_max_tokens_is_sent_when_configured
    adapter = Ezclaw::LLM::OpenRouter.new(model: "anthropic/claude-sonnet-4", max_tokens: 16384, reasoning_max_tokens: 8192)
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(status: 200, body: OK_BODY, headers: { "Content-Type" => "application/json" })

    adapter.chat(messages: [{ role: "user", content: "Hi" }])

    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions") { |req|
      JSON.parse(req.body)["reasoning"] == { "max_tokens" => 8192 }
    }
  end

  def test_reasoning_is_omitted_by_default
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(status: 200, body: OK_BODY, headers: { "Content-Type" => "application/json" })

    @adapter.chat(messages: [{ role: "user", content: "Hi" }])

    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions") { |req|
      !JSON.parse(req.body).key?("reasoning")
    }
  end

  def test_unattended_context_retries_aggressively
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(status: 529, body: "overloaded").times(5)

    # Stub the sleep seam so the test doesn't actually wait ~110s.
    slept = []
    @adapter.define_singleton_method(:sleep_for) { |s| slept << s }

    assert_raises(Ezclaw::LLM::APIError) do
      @adapter.chat(messages: [{ role: "user", content: "test" }], interactive: false)
    end
    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions", times: 5)
    assert_equal 4, slept.length
  end
  def test_default_timeout_is_120
    assert_equal 120, @adapter.instance_variable_get(:@conn).options.timeout
  end

  def test_timeout_seconds_is_configurable
    adapter = Ezclaw::LLM::OpenRouter.new(model: "anthropic/claude-sonnet-4", max_tokens: 1024, timeout_seconds: 600)
    assert_equal 600, adapter.instance_variable_get(:@conn).options.timeout
  end

  # Anthropic models on OpenRouter honor cache_control breakpoints on content
  # blocks. The system prompt (role files + memory) is ~90% of input tokens
  # and identical across calls, so marking it ephemeral-cachable cuts input
  # spend roughly 60-70% for tool-loop-heavy bots.
  def test_system_message_gets_cache_control_for_anthropic_model
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({ choices: [{ message: { role: "assistant", content: "ok" } }], usage: { prompt_tokens: 1, completion_tokens: 1 } }),
        headers: { "Content-Type" => "application/json" }
      )

    @adapter.chat(messages: [{ role: "system", content: "You are helpful." }, { role: "user", content: "Hi" }])

    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions") { |req|
      sys = JSON.parse(req.body)["messages"].first
      sys["role"] == "system" &&
        sys["content"].is_a?(Array) &&
        sys["content"].first["type"] == "text" &&
        sys["content"].first["text"] == "You are helpful." &&
        sys["content"].first["cache_control"] == { "type" => "ephemeral" }
    }
  end

  # Other providers may reject the unknown cache_control field, so only
  # anthropic/* models get the annotation.
  def test_no_cache_control_for_non_anthropic_model
    adapter = Ezclaw::LLM::OpenRouter.new(model: "openai/gpt-5", max_tokens: 1024)
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({ choices: [{ message: { role: "assistant", content: "ok" } }], usage: { prompt_tokens: 1, completion_tokens: 1 } }),
        headers: { "Content-Type" => "application/json" }
      )

    adapter.chat(messages: [{ role: "system", content: "You are helpful." }, { role: "user", content: "Hi" }])

    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions") { |req|
      sys = JSON.parse(req.body)["messages"].first
      sys["role"] == "system" && sys["content"] == "You are helpful."
    }
  end

  # Tool loops re-send the entire conversation (every prior tool result) on
  # each iteration. A breakpoint on the final message caches that prefix, so
  # the next iteration reads it at ~10% price instead of full price.
  def test_last_message_gets_cache_control_for_anthropic_model
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({ choices: [{ message: { role: "assistant", content: "ok" } }], usage: { prompt_tokens: 1, completion_tokens: 1 } }),
        headers: { "Content-Type" => "application/json" }
      )

    @adapter.chat(messages: [{ role: "system", content: "sys" }, { role: "user", content: "Hi" }])

    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions") { |req|
      user = JSON.parse(req.body)["messages"].last
      user["role"] == "user" &&
        user["content"].is_a?(Array) &&
        user["content"].first["type"] == "text" &&
        user["content"].first["text"] == "Hi" &&
        user["content"].first["cache_control"] == { "type" => "ephemeral" }
    }
  end

  # An assistant message with only tool_calls has nil content — the
  # breakpoint must walk back to the last message that can carry it.
  def test_prefix_breakpoint_skips_messages_without_content
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({ choices: [{ message: { role: "assistant", content: "ok" } }], usage: { prompt_tokens: 1, completion_tokens: 1 } }),
        headers: { "Content-Type" => "application/json" }
      )

    @adapter.chat(messages: [
      { role: "system", content: "sys" },
      { role: "user", content: "Hi" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", name: "foo", arguments: {} }] }
    ])

    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions") { |req|
      msgs = JSON.parse(req.body)["messages"]
      last = msgs.last
      last["role"] == "assistant" && last["content"].nil? &&
        msgs[1]["content"].is_a?(Array) &&
        msgs[1]["content"].first["cache_control"] == { "type" => "ephemeral" }
    }
  end

  def test_no_prefix_breakpoint_for_non_anthropic_model
    adapter = Ezclaw::LLM::OpenRouter.new(model: "openai/gpt-5", max_tokens: 1024)
    stub_request(:post, "https://openrouter.ai/api/v1/chat/completions")
      .to_return(
        status: 200,
        body: JSON.generate({ choices: [{ message: { role: "assistant", content: "ok" } }], usage: { prompt_tokens: 1, completion_tokens: 1 } }),
        headers: { "Content-Type" => "application/json" }
      )

    adapter.chat(messages: [{ role: "system", content: "sys" }, { role: "user", content: "Hi" }])

    assert_requested(:post, "https://openrouter.ai/api/v1/chat/completions") { |req|
      user = JSON.parse(req.body)["messages"].last
      user["role"] == "user" && user["content"] == "Hi"
    }
  end

end
