# frozen_string_literal: true

module Ezclaw
  module LLM
    class OpenRouter < Base
      BASE_URL = "https://openrouter.ai/api/v1/chat/completions"

      def initialize(model:, max_tokens: 4096, api_key_env: "OPENROUTER_API_KEY", timeout_seconds: 120,
                     reasoning_max_tokens: nil)
        super(model: model, max_tokens: max_tokens)
        @api_key = ENV.fetch(api_key_env)
        @reasoning_max_tokens = reasoning_max_tokens
        @conn = Faraday.new(url: BASE_URL) do |f|
          f.request :json
          f.response :json
          f.options.timeout = timeout_seconds
          f.options.open_timeout = 15
          f.adapter Faraday.default_adapter
        end
      end

      def chat(messages:, tools: [], model: nil, interactive: true)
        with_retries(interactive: interactive) do
          body = build_request(messages, tools, model)
          response = @conn.post { |req|
            req.headers["Authorization"] = "Bearer #{@api_key}"
            req.headers["Content-Type"] = "application/json"
            req.body = JSON.generate(body)
          }

          unless response.status == 200
            raise APIError.new("HTTP #{response.status}: #{response.body}", status: response.status)
          end

          parse_response(response.body)
        end
      end

      private

      def build_request(messages, tools, model)
        effective_model = model || @model
        cacheable = cacheable?(effective_model)
        normalized = messages.map { |m| normalize_message(m, cache_system: cacheable) }
        add_prefix_breakpoint(normalized) if cacheable
        body = {
          model: effective_model,
          messages: normalized,
          max_tokens: @max_tokens
        }
        body[:tools] = tools.map { |t| openai_tool(t) } if tools.any?
        body[:reasoning] = { max_tokens: @reasoning_max_tokens } if @reasoning_max_tokens
        body
      end

      # Anthropic models on OpenRouter honor Anthropic-style cache_control
      # breakpoints on content blocks. The system prompt (persona + memory)
      # is the bulk of input tokens and identical across calls, so marking it
      # cacheable saves real money for tool-loop-heavy bots. Other providers
      # may reject the unknown field, so only annotate anthropic/* models.
      def cacheable?(model)
        model.to_s.start_with?("anthropic/")
      end

      # Agentic loops re-send the entire conversation — every prior tool
      # result — on each iteration. A breakpoint on the final content-bearing
      # message caches that prefix, so the next iteration reads it at ~10%
      # price instead of full price. Skips messages with no content (e.g. an
      # assistant turn that only carries tool_calls).
      def add_prefix_breakpoint(messages)
        messages.reverse_each do |msg|
          content = msg[:content]
          next if content.nil? || content == ""

          if content.is_a?(String)
            msg[:content] = [
              { type: "text", text: content, cache_control: { type: "ephemeral" } }
            ]
          elsif content.is_a?(Array) && content.any?
            last = content.last.dup
            last[:cache_control] = { type: "ephemeral" }
            content[-1] = last
          end
          return
        end
      end

      def normalize_message(msg, cache_system: false)
        role = msg[:role] || msg["role"]
        content = msg[:content] || msg["content"]
        tool_call_id = msg[:tool_call_id] || msg["tool_call_id"]
        tool_calls = msg[:tool_calls] || msg["tool_calls"]

        result = { role: role, content: openai_content(content) }
        if cache_system && role == "system" && result[:content].is_a?(String)
          result[:content] = [
            { type: "text", text: result[:content], cache_control: { type: "ephemeral" } }
          ]
        end
        result[:tool_call_id] = tool_call_id if tool_call_id

        # Preserve tool_calls on assistant messages (OpenAI format)
        if role == "assistant" && tool_calls&.any?
          result[:tool_calls] = tool_calls.map { |tc|
            {
              id: tc[:id],
              type: "function",
              function: { name: tc[:name], arguments: JSON.generate(tc[:arguments]) }
            }
          }
        end

        result
      end

      # Translates normalized content into OpenAI's chat format. A plain String
      # passes through unchanged; an array of normalized blocks (text/image) is
      # mapped to OpenAI multimodal parts, encoding our internal image
      # representation as a base64 data URI under image_url.
      def openai_content(content)
        return content unless content.is_a?(Array)

        content.map do |block|
          type = block[:type] || block["type"]
          case type
          when "image"
            media_type = block[:media_type] || block["media_type"]
            data = block[:data] || block["data"]
            {
              type: "image_url",
              image_url: { url: "data:#{media_type};base64,#{data}" }
            }
          when "text"
            { type: "text", text: block[:text] || block["text"] }
          else
            block
          end
        end
      end

      def openai_tool(tool)
        {
          type: "function",
          function: {
            name: tool[:name],
            description: tool[:description],
            parameters: tool[:parameters]
          }
        }
      end

      # A 200 is not proof of an answer: OpenRouter can return keep-alive
      # whitespace only (parsed to nil), an error object when the upstream fails
      # after headers are sent, or a choice with a null message. All of these
      # are retried as transient, and the message carries a body snippet so the
      # next occurrence is diagnosable from logs.
      def parse_response(body)
        msg = body.is_a?(String) ? (JSON.parse(body) rescue nil) : body
        unless msg.is_a?(Hash)
          raise APIError.new("Malformed 200 response: #{snippet(body)}", transient: true)
        end
        if msg["error"]
          raise APIError.new("Error in 200 response: #{snippet(msg)}", transient: true)
        end

        first_choice = msg["choices"]&.first
        choice = first_choice.is_a?(Hash) ? first_choice["message"] : nil
        unless choice.is_a?(Hash)
          raise APIError.new("No message in 200 response: #{snippet(msg)}", transient: true)
        end
        usage = msg["usage"] || {}
        reasoning = choice["reasoning"]

        tool_calls = nil
        if choice["tool_calls"]&.any?
          tool_calls = choice["tool_calls"].map do |tc|
            {
              id: tc["id"],
              name: tc.dig("function", "name"),
              arguments: JSON.parse(tc.dig("function", "arguments") || "{}")
            }
          end
        end

        {
          role: "assistant",
          content: choice["content"],
          tool_calls: tool_calls,
          usage: {
            input: usage["prompt_tokens"],
            output: usage["completion_tokens"],
            cached: usage.dig("prompt_tokens_details", "cached_tokens"),
            reasoning: usage.dig("completion_tokens_details", "reasoning_tokens")
          },
          finish_reason: first_choice["finish_reason"],
          id: msg["id"],
          reasoning_chars: reasoning.is_a?(String) ? reasoning.length : nil
        }
      end

      def snippet(body)
        text = body.is_a?(String) ? body : JSON.generate(body)
        text = text.inspect if text.strip.empty?
        text[0, 500]
      end
    end
  end
end
