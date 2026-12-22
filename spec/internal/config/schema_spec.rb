# frozen_string_literal: true

require "spec_helper"
require "yaml"
require "internal/config/schema"

RSpec.describe Internal::Config do
  describe Internal::Config::AiAgent do
    it "falls back role-specific models to model when unset" do
      agent = described_class.new(bin: "claude", model: "claude-opus-4-8", effort: "xhigh")

      expect(agent.model_for(:selector)).to eq("claude-opus-4-8")
    end

    it "prefers the role-specific model when set" do
      agent = described_class.new(
        bin: "claude", model: "claude-opus-4-8", effort: "xhigh", selector_model: "claude-sonnet-5"
      )

      expect(agent.model_for(:selector)).to eq("claude-sonnet-5")
    end

    it "defaults used_fix_max_retries to 2 when absent" do
      agent = described_class.new(bin: "claude", model: "claude-opus-4-8")

      expect(agent.used_fix_max_retries).to eq(2)
    end

    it "accepts 0 for used_fix_max_retries to disable repair" do
      agent = described_class.new(bin: "claude", model: "claude-opus-4-8", used_fix_max_retries: 0)

      expect(agent.used_fix_max_retries).to eq(0)
    end

    it "defaults print_timeout to 15m when absent" do
      agent = described_class.new(bin: "agy", model: "gemini-3.8-flash-high")

      expect(agent.print_timeout).to eq("15m")
    end

    it "keeps an explicit print_timeout" do
      agent = described_class.new(bin: "agy", model: "gemini-3.8-flash-high", print_timeout: "20m")

      expect(agent.print_timeout).to eq("20m")
    end
  end

  describe Internal::Config::Voicepeak do
    def build(**overrides)
      described_class.new({
        bin: "voicepeak", interval_sec: 1, max_retries: 4, retry_base_sec: 2, timeout_sec: 10,
        chunk_gap_sec: 0.4, mid_pause_sec: 1.0, long_pause_sec: 2.0
      }.merge(overrides))
    end

    it "leaves speed nil when absent" do
      expect(build.speed).to be_nil
    end

    [50, 200].each do |speed|
      it "accepts speed #{speed}" do
        expect(build(speed: speed).speed).to eq(speed)
      end
    end

    [49, 201, 1.1].each do |speed|
      it "rejects speed #{speed}" do
        expect { build(speed: speed) }.to raise_error(Dry::Struct::Error, /speed/)
      end
    end
  end

  describe Internal::Config::RssFeedSource do
    it "requires url" do
      expect { described_class.new(name: "none") }.to raise_error(Dry::Struct::Error, /url/)
    end

    it "accepts name and url" do
      expect(described_class.new(name: "single", url: "https://a").url).to eq("https://a")
    end

    it "rejects a priority value outside the allowed enum" do
      expect do
        described_class.new(name: "x", url: "https://a", priority: "medium")
      end.to raise_error(Dry::Struct::Error, /priority/)
    end
  end

  describe Internal::Config::Collect do
    let(:required_settings) do
      {
        lookback_hours: 24, retention_days: 30, fetch_threads: 5,
        fetch_retry_timeout_sec: 300, fetch_retry_base_sec: 2, fetch_retry_max_interval_sec: 10,
        fetch_failure_abort_threshold: 3
      }
    end

    it "defaults fetch_skip_minutes to 5 when absent" do
      collect = described_class.new(required_settings)

      expect(collect.fetch_skip_minutes).to eq(5)
    end

    it "defaults used_news_history_episodes to 4 when absent" do
      collect = described_class.new(required_settings)

      expect(collect.used_news_history_episodes).to eq(4)
    end

    it "coerces the fetch_retry_* settings to Float" do
      collect = described_class.new(required_settings)

      expect([collect.fetch_retry_timeout_sec, collect.fetch_retry_base_sec, collect.fetch_retry_max_interval_sec])
        .to eq([300.0, 2.0, 10.0])
    end

    [
      :fetch_threads,
      :fetch_retry_timeout_sec,
      :fetch_retry_base_sec,
      :fetch_retry_max_interval_sec,
      :fetch_failure_abort_threshold
    ].each do |key|
      it "rejects a non-positive #{key}" do
        expect { described_class.new(required_settings.merge(key => 0)) }.to raise_error(Dry::Struct::Error, /#{key}/)
      end
    end
  end

  describe Internal::Config::Cloudflare do
    def build(**overrides)
      described_class.new({
        account_id: "acct", worker_name: "miyamai-news",
        bucket: "miyamai-news", public_base: "https://news.example.com",
        retention_episodes: 5,
      }.merge(overrides))
    end

    it "defaults episode_prefix to episodes when absent" do
      expect(build.episode_prefix).to eq("episodes")
    end

    it "keeps an explicit episode_prefix" do
      expect(build(episode_prefix: "media").episode_prefix).to eq("media")
    end

    it "requires public_base" do
      expect { described_class.new(account_id: "a", worker_name: "w", bucket: "b") }
        .to raise_error(Dry::Struct::Error, /public_base/)
    end
  end

  describe Internal::Config::Category do
    it "requires both label and description" do
      expect { described_class.new(label: "AI") }.to raise_error(Dry::Struct::Error, /description/)
    end
  end

  describe Internal::Config::Mixer do
    it "defaults voice_boost_db to 0.0 when absent" do
      mixer = described_class.new(bgm_volume: 0.2, intro_sec: 3, tail_sec: 3, fade_sec: 4)

      expect(mixer.voice_boost_db).to eq(0.0)
    end

    it "coerces integer-typed seconds fields to Float" do
      mixer = described_class.new(bgm_volume: 0.2, intro_sec: 3, tail_sec: 3, fade_sec: 4)

      expect(mixer.intro_sec).to eq(3.0)
    end
  end

  describe Internal::Config::AppConfig do
    it "builds successfully with every section present" do
      data = YAML.safe_load_file(File.expand_path("../../fixtures/config.yaml", __dir__))

      expect { described_class.new(data) }.not_to raise_error
    end

    it "builds successfully with only the digest-required sections" do
      data = YAML.safe_load_file(File.expand_path("../../fixtures/config_digest.yaml", __dir__))

      cfg = described_class.new(data)
      expect(cfg.voicepeak).to be_nil
      expect(cfg.mixer).to be_nil
    end

    it "defaults pipeline.until to digest when the pipeline section is absent" do
      cfg = described_class.new({})

      expect(cfg.pipeline.until).to eq("digest")
    end

    it "raises Dry::Struct::Error when a section has the wrong type" do
      data = YAML.safe_load_file(File.expand_path("../../fixtures/config.yaml", __dir__))
      data["cloudflare"]["bucket"] = ["not", "a", "string"]

      expect { described_class.new(data) }.to raise_error(Dry::Struct::Error)
    end
  end
end
