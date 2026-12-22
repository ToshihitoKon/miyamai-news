# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "stringio"
require "episode"
require "voice_synthesizer"

RSpec.describe VoiceSynthesizer do
  let(:work_dir) { Dir.mktmpdir }
  let(:now) { Time.utc(2026, 7, 14, 12, 0, 0) } # afternoon slot
  let(:episode) { Episode.new(now: now) }
  let(:script_path) { File.join(work_dir, "script.txt") }
  let(:success_status) { instance_double(Process::Status, success?: true, exitstatus: 0) }
  let(:failure_status) { instance_double(Process::Status, success?: false, exitstatus: 1) }

  before do
    File.write(script_path, "こんにちは。今日のニュースです。")
    # VOICEPEAK は実機に存在しないため、実行可否チェックとプロセスグループ解決をstubする。
    allow(File).to receive(:executable?).and_return(true)
    allow(Process).to receive(:getpgid).and_return(99_999)
    allow(Process).to receive(:kill)
    allow_any_instance_of(described_class).to receive(:sleep)
  end

  after { FileUtils.remove_entry(work_dir) }

  def fake_wait_thr(status)
    double("wait_thr", pid: 4242, join: true, value: status, alive?: false)
  end

  describe "#synthesize" do
    context "when voice_path already exists" do
      it "skips synthesis entirely and reuses the existing mp3" do
        existing_voice_path = File.join(work_dir, "voice_20260714_afternoon.mp3")
        File.write(existing_voice_path, "already synthesized")
        allow(Open3).to receive(:popen3)

        synth = described_class.new(work_dir: work_dir, episode: episode)
        voice_path = synth.synthesize(script_path)

        expect(voice_path).to eq(existing_voice_path)
        # before ブロックで File.executable? は true をstubしているため、実行可否チェック
        # 自体が呼ばれていないことは「VOICEPEAK起動(popen3)が発生していない」ことで確認する。
        expect(Open3).not_to have_received(:popen3)
      end
    end

    context "success" do
      it "synthesizes each chunk via VOICEPEAK and concatenates with ffmpeg, without a real binary" do
        written_wavs = []

        allow(Open3).to receive(:popen3) do |*cmd|
          out_path = cmd[cmd.index("--out") + 1]
          File.write(out_path, "fake wav")
          written_wavs << out_path
          [StringIO.new, StringIO.new, StringIO.new, fake_wait_thr(success_status)]
        end
        allow(Open3).to receive(:capture3).and_return(["", "", success_status])

        synth = described_class.new(work_dir: work_dir, episode: episode)
        voice_path = synth.synthesize(script_path)

        expect(voice_path).to eq(File.join(work_dir, "voice_20260714_afternoon.mp3"))
        expect(written_wavs).not_to be_empty
        expect(written_wavs).to all(match(%r{/\d{4}_\h{8}\.wav\z}))
        expect(Open3).to have_received(:popen3).at_least(:once)
        expect(Process).not_to have_received(:kill)
        expect(Open3).to have_received(:capture3).at_least(:once) # ffmpeg concat (+ silence)
      end

      it "does not sleep after the last chunk is synthesized" do
        allow(Open3).to receive(:popen3) do |*cmd|
          out_path = cmd[cmd.index("--out") + 1]
          File.write(out_path, "fake wav")
          [StringIO.new, StringIO.new, StringIO.new, fake_wait_thr(success_status)]
        end
        allow(Open3).to receive(:capture3).and_return(["", "", success_status])

        synth = described_class.new(work_dir: work_dir, episode: episode)
        allow(synth).to receive(:sleep)

        synth.synthesize(script_path)

        # fixture script (前述の before ブロック) は2チャンクに分割される。
        # チャンク間の1回だけ sleep し、最後のチャンクの後には sleep しない。
        expect(synth).to have_received(:sleep).exactly(1).time
      end
    end

    context "wav chunk reuse" do
      it "re-synthesizes a chunk whose old wav filename does not carry the current text's digest" do
        wav_dir = File.join(work_dir, "wav_20260714_afternoon")
        FileUtils.mkdir_p(wav_dir)
        File.write(File.join(wav_dir, "0000.wav"), "stale wav from a previous run")

        allow(Open3).to receive(:popen3) do |*cmd|
          out_path = cmd[cmd.index("--out") + 1]
          File.write(out_path, "fake wav")
          [StringIO.new, StringIO.new, StringIO.new, fake_wait_thr(success_status)]
        end
        allow(Open3).to receive(:capture3).and_return(["", "", success_status])

        synth = described_class.new(work_dir: work_dir, episode: episode)
        synth.synthesize(script_path)

        expect(Open3).to have_received(:popen3).twice # 2チャンクとも再合成される
      end

      it "synthesizes a chunk again when its wav is empty" do
        wav_dir = File.join(work_dir, "wav_20260714_afternoon")
        FileUtils.mkdir_p(wav_dir)
        synth = described_class.new(work_dir: work_dir, episode: episode)
        File.write(synth.send(:wav_chunk_path, wav_dir, 0, "こんにちは。"), "")

        allow(Open3).to receive(:popen3) do |*cmd|
          File.write(cmd[cmd.index("--out") + 1], "fake wav")
          [StringIO.new, StringIO.new, StringIO.new, fake_wait_thr(success_status)]
        end
        allow(Open3).to receive(:capture3).and_return(["", "", success_status])

        synth.synthesize(script_path)

        expect(Open3).to have_received(:popen3).twice
      end

      it "reuses a chunk whose wav filename already carries the current text's digest" do
        wav_dir = File.join(work_dir, "wav_20260714_afternoon")
        FileUtils.mkdir_p(wav_dir)
        synth = described_class.new(work_dir: work_dir, episode: episode)
        first_chunk_path = synth.send(:wav_chunk_path, wav_dir, 0, "こんにちは。")
        File.write(first_chunk_path, "already synthesized wav")

        allow(Open3).to receive(:popen3) do |*cmd|
          out_path = cmd[cmd.index("--out") + 1]
          File.write(out_path, "fake wav")
          [StringIO.new, StringIO.new, StringIO.new, fake_wait_thr(success_status)]
        end
        allow(Open3).to receive(:capture3).and_return(["", "", success_status])

        synth.synthesize(script_path)

        expect(Open3).to have_received(:popen3).once # 2チャンク目のみ合成される
      end
    end

    context "when VOICEPEAK crashes immediately after launch" do
      it "treats Errno::ESRCH from getpgid as a synthesis failure and retries with backoff" do
        allow(Process).to receive(:getpgid).and_raise(Errno::ESRCH)
        allow(Open3).to receive(:popen3).and_return([StringIO.new, StringIO.new, StringIO.new, fake_wait_thr(success_status)])

        synth = described_class.new(work_dir: work_dir, episode: episode)

        expect { synth.synthesize(script_path) }.to raise_error(/VOICEPEAK exited immediately after launch/)
        expect(Open3).to have_received(:popen3).exactly(synth.send(:max_retries) + 1).times
      end
    end

    context "failure" do
      it "retries a failed chunk with backoff and eventually raises with the short stderr reason intact" do
        allow(Open3).to receive(:popen3) do |*_cmd|
          [StringIO.new, StringIO.new, StringIO.new("synthesis error"), fake_wait_thr(failure_status)]
        end

        synth = described_class.new(work_dir: work_dir, episode: episode)

        expect { synth.synthesize(script_path) }.to raise_error(/VOICEPEAK synthesis failed: synthesis error/)
        expect(Open3).to have_received(:popen3).exactly(synth.send(:max_retries) + 1).times
      end

      it "leaves no wav that a failed synthesis wrote partway, so a rerun synthesizes the chunk again" do
        allow(Open3).to receive(:popen3) do |*cmd|
          File.write(cmd[cmd.index("--out") + 1], "truncated wav")
          [StringIO.new, StringIO.new, StringIO.new("synthesis error"), fake_wait_thr(failure_status)]
        end
        wav_dir = File.join(work_dir, "wav_20260714_afternoon")

        synth = described_class.new(work_dir: work_dir, episode: episode)

        expect { synth.synthesize(script_path) }.to raise_error(/VOICEPEAK synthesis failed/)
        expect(Dir.children(wav_dir)).to be_empty
      end

      it "treats an empty output file as a failed synthesis" do
        allow(Open3).to receive(:popen3) do |*cmd|
          File.write(cmd[cmd.index("--out") + 1], "")
          [StringIO.new, StringIO.new, StringIO.new, fake_wait_thr(success_status)]
        end
        wav_dir = File.join(work_dir, "wav_20260714_afternoon")

        synth = described_class.new(work_dir: work_dir, episode: episode)

        expect { synth.synthesize(script_path) }.to raise_error(described_class::SynthesisError, /did not produce/)
        expect(Dir.children(wav_dir)).to be_empty
      end

      it "does not keep a wav left by an earlier attempt when a retry writes nothing" do
        attempts = 0
        allow(Open3).to receive(:popen3) do |*cmd|
          attempts += 1
          File.write(cmd[cmd.index("--out") + 1], "truncated wav") if attempts == 1
          status = attempts == 1 ? failure_status : success_status
          [StringIO.new, StringIO.new, StringIO.new("synthesis error"), fake_wait_thr(status)]
        end
        wav_dir = File.join(work_dir, "wav_20260714_afternoon")

        synth = described_class.new(work_dir: work_dir, episode: episode)

        expect { synth.synthesize(script_path) }.to raise_error(/did not produce an audio file/)
        expect(Dir.children(wav_dir)).to be_empty
      end

      it "stops VOICEPEAK and removes its output when interrupted while waiting for it" do
        running = double("wait_thr", pid: 4242, alive?: true)
        allow(running).to receive(:join).and_raise(Interrupt)
        allow(Open3).to receive(:popen3) do |*cmd|
          File.write(cmd[cmd.index("--out") + 1], "half written wav")
          [StringIO.new, StringIO.new, StringIO.new, running]
        end
        allow(Process).to receive(:kill)
        wav_dir = File.join(work_dir, "wav_20260714_afternoon")

        synth = described_class.new(work_dir: work_dir, episode: episode)

        expect { synth.synthesize(script_path) }.to raise_error(Interrupt)
        expect(Process).to have_received(:kill).with("TERM", -99_999)
        expect(Dir.children(wav_dir)).to be_empty
      end

      it "kills a hung VOICEPEAK once per attempt and retries" do
        hung = double("wait_thr", pid: 4242, join: nil, alive?: true)
        allow(Open3).to receive(:popen3).and_return([StringIO.new, StringIO.new, StringIO.new, hung])

        synth = described_class.new(work_dir: work_dir, episode: episode)

        expect { synth.synthesize(script_path) }.to raise_error(described_class::SynthesisError, /did not respond/)
        attempts = synth.send(:max_retries) + 1
        expect(Process).to have_received(:kill).with("TERM", -99_999).exactly(attempts).times
      end

      it "keeps retrying when killing a hung VOICEPEAK hits a group of zombies (EPERM on macOS)" do
        hung = double("wait_thr", pid: 4242, join: nil, alive?: true)
        allow(Open3).to receive(:popen3).and_return([StringIO.new, StringIO.new, StringIO.new, hung])
        allow(Process).to receive(:kill).and_raise(Errno::EPERM)

        synth = described_class.new(work_dir: work_dir, episode: episode)

        expect { synth.synthesize(script_path) }.to raise_error(described_class::SynthesisError, /did not respond/)
        expect(Open3).to have_received(:popen3).exactly(synth.send(:max_retries) + 1).times
      end

      it "removes the output even when a second interruption hits while stopping VOICEPEAK" do
        running = double("wait_thr", pid: 4242, alive?: true)
        allow(running).to receive(:join).and_raise(Interrupt)
        allow(Open3).to receive(:popen3) do |*cmd|
          File.write(cmd[cmd.index("--out") + 1], "half written wav")
          [StringIO.new, StringIO.new, StringIO.new, running]
        end
        allow(Process).to receive(:kill).and_raise(Interrupt)
        wav_dir = File.join(work_dir, "wav_20260714_afternoon")

        synth = described_class.new(work_dir: work_dir, episode: episode)

        expect { synth.synthesize(script_path) }.to raise_error(Interrupt)
        expect(Dir.children(wav_dir)).to be_empty
      end

      it "still sends KILL and removes the output when another interruption arrives while waiting after TERM" do
        running = double("wait_thr", pid: 4242, alive?: true)
        allow(running).to receive(:join).and_raise(Interrupt)
        allow(Open3).to receive(:popen3) do |*cmd|
          File.write(cmd[cmd.index("--out") + 1], "half written wav")
          [StringIO.new, StringIO.new, StringIO.new, running]
        end
        term_sent = Queue.new
        release = Queue.new
        allow(Process).to receive(:kill) { |signal, _pgid| term_sent << true if signal == "TERM" }
        allow_any_instance_of(described_class).to receive(:sleep) { |_synth, _sec| release.pop }
        wav_dir = File.join(work_dir, "wav_20260714_afternoon")

        synth = described_class.new(work_dir: work_dir, episode: episode)
        worker = Thread.new { synth.synthesize(script_path) }
        worker.report_on_exception = false
        term_sent.pop
        worker.raise(Interrupt)
        release << true

        expect { worker.join }.to raise_error(Interrupt)
        expect(Process).to have_received(:kill).with("KILL", -99_999)
        expect(Dir.children(wav_dir)).to be_empty
      end

      it "does not retry an error that is not a VOICEPEAK failure" do
        allow(Open3).to receive(:popen3).and_raise(FrozenError, "can't modify")

        synth = described_class.new(work_dir: work_dir, episode: episode)

        expect { synth.synthesize(script_path) }.to raise_error(FrozenError)
        expect(Open3).to have_received(:popen3).once
      end

      it "aborts when VOICEPEAK is not executable" do
        allow(File).to receive(:executable?).and_return(false)

        synth = described_class.new(work_dir: work_dir, episode: episode)
        expect { synth.synthesize(script_path) }.to raise_error(SystemExit)
      end
    end

    context "with a real child process (no Open3 mock)" do
      # パイプバッファ（多くの環境で64KB）を超える量の stdout を書き出すダミー
      # VOICEPEAK を実際に起動する。stdout を読まずに join を待つ実装だと、子プロセスの
      # write がブロックしたまま timeout_sec を超え、偽ハングと誤判定してしまう。
      let(:chatty_bin_path) do
        path = File.join(work_dir, "chatty_voicepeak.sh")
        File.write(path, <<~SH)
          #!/bin/sh
          out_path=""
          while [ "$#" -gt 0 ]; do
            if [ "$1" = "--out" ]; then
              out_path="$2"
            fi
            shift
          done
          yes "dummy VOICEPEAK output line for pipe buffer pressure" | head -n 20000
          echo "fake wav" > "$out_path"
        SH
        FileUtils.chmod("+x", path)
        path
      end

      before { allow(Config.voicepeak).to receive(:bin).and_return(chatty_bin_path) }

      it "does not falsely time out even when the child writes more than the pipe buffer holds" do
        allow(Config.voicepeak).to receive(:timeout_sec).and_return(5)

        synth = described_class.new(work_dir: work_dir, episode: episode)
        out_path = File.join(work_dir, "chunk.wav")

        expect { synth.send(:run_voicepeak, "text", out_path) }.not_to raise_error
        expect(File.read(out_path)).to eq("fake wav\n")
      end
    end

    context "with a quiet real child process (fd leak check)" do
      # パイプバッファを超えない少量出力のダミー VOICEPEAK。偽タイムアウト（上の
      # context）の影響を受けずに、stdout/stderr の close 漏れだけを切り分けて検証する。
      let(:quiet_bin_path) do
        path = File.join(work_dir, "quiet_voicepeak.sh")
        File.write(path, <<~SH)
          #!/bin/sh
          out_path=""
          while [ "$#" -gt 0 ]; do
            if [ "$1" = "--out" ]; then
              out_path="$2"
            fi
            shift
          done
          echo "a bit of stdout"
          echo "a bit of stderr" >&2
          echo "fake wav" > "$out_path"
        SH
        FileUtils.chmod("+x", path)
        path
      end

      before { allow(Config.voicepeak).to receive(:bin).and_return(quiet_bin_path) }

      it "closes both stdout and stderr pipes after a successful run (no fd leak)" do
        synth = described_class.new(work_dir: work_dir, episode: episode)
        out_path = File.join(work_dir, "chunk.wav")
        opened_pipes = []

        original_popen3 = Open3.method(:popen3)
        allow(Open3).to receive(:popen3) do |*args, **kwargs|
          stdin, stdout, stderr, wait_thr = original_popen3.call(*args, **kwargs)
          opened_pipes << stdout << stderr
          [stdin, stdout, stderr, wait_thr]
        end

        synth.send(:run_voicepeak, "text", out_path)

        expect(opened_pipes).not_to be_empty
        expect(opened_pipes).to all(be_closed)
      end
    end
  end

  describe "#split_chunks" do
    subject(:split_chunks) { described_class.new(work_dir: work_dir, episode: episode).send(:split_chunks, script) }

    context "without any interval tag" do
      let(:script) { "こんにちは。今日のニュースです。" }

      it "marks every chunk as :short" do
        expect(split_chunks).to eq(
          [
            { text: "こんにちは。", pause: :short },
            { text: "今日のニュースです。", pause: :short }
          ]
        )
      end
    end

    context "with a [interval:long] tag between sentences" do
      let(:script) { "最初のカテゴリです。[interval:long]続いてのカテゴリです。" }

      it "attaches :long to the chunk right before the tag and drops the tag text" do
        expect(split_chunks).to eq(
          [
            { text: "最初のカテゴリです。", pause: :long },
            { text: "続いてのカテゴリです。", pause: :short }
          ]
        )
      end
    end

    context "with a [interval:mid] tag between sentences" do
      let(:script) { "メインニュースです。[interval:mid]ほかにも話題がありました。" }

      it "attaches :mid to the chunk right before the tag" do
        expect(split_chunks).to eq(
          [
            { text: "メインニュースです。", pause: :mid },
            { text: "ほかにも話題がありました。", pause: :short }
          ]
        )
      end
    end

    context "when consecutive tags leave no text between them" do
      let(:script) { "最初の文です。[interval:mid][interval:long]次の文です。" }

      it "does not raise and keeps the earlier tag's pause (later tag is dropped)" do
        expect(split_chunks).to eq(
          [
            { text: "最初の文です。", pause: :mid },
            { text: "次の文です。", pause: :short }
          ]
        )
      end
    end

    context "when a sentence exceeds MAX_CHARS and is followed by a tag" do
      let(:long_sentence) { "あ" * 200 }
      let(:script) { "#{long_sentence}。[interval:long]次のカテゴリです。" }

      it "keeps :short between split fragments and puts the long pause only on the last fragment before the tag" do
        result = split_chunks

        # 最後の要素はタグの後ろの文（次のカテゴリです。）で :short。
        # それより前が、140字超の1文を分割した断片群であり、:long は最後の断片にだけ乗る。
        after_tag = result.last
        fragments = result[0..-2]
        expect(fragments.size).to be > 1
        expect(fragments[0..-2].map { |c| c[:pause] }).to all(eq(:short))
        expect(fragments.last[:pause]).to eq(:long)
        expect(after_tag).to eq({ text: "次のカテゴリです。", pause: :short })

        # タグ自体はどのテキストにも残らない。
        expect(result.map { |c| c[:text] }.join).not_to include("[interval:")
      end
    end
  end

  describe "#synthesize_wavs" do
    it "writes one wav per chunk into the given dir and returns their paths in chunk order" do
      allow(Open3).to receive(:popen3) do |*cmd|
        File.write(cmd[cmd.index("--out") + 1], "fake wav")
        [StringIO.new, StringIO.new, StringIO.new, fake_wait_thr(success_status)]
      end
      synth = described_class.new(work_dir: work_dir, episode: episode)
      chunks = [{ text: "一つ目。", pause: :short }, { text: "二つ目。", pause: :short }]
      wav_dir = File.join(work_dir, "check")

      paths = synth.synthesize_wavs(chunks, wav_dir)

      expect(paths.map { |p| File.basename(p) }).to match([/\A0000_\h{8}\.wav\z/, /\A0001_\h{8}\.wav\z/])
      expect(paths).to all(satisfy { |p| File.dirname(p) == wav_dir && File.exist?(p) })
    end

    it "reuses an existing wav and does not launch VOICEPEAK for it" do
      synth = described_class.new(work_dir: work_dir, episode: episode)
      wav_dir = File.join(work_dir, "check")
      FileUtils.mkdir_p(wav_dir)
      File.write(synth.send(:wav_chunk_path, wav_dir, 0, "一つ目。"), "cached")
      allow(Open3).to receive(:popen3)

      synth.synthesize_wavs([{ text: "一つ目。", pause: :short }], wav_dir)

      expect(Open3).not_to have_received(:popen3)
    end

    context "with voicepeak.speed" do
      let(:synth) { described_class.new(work_dir: work_dir, episode: episode) }
      let(:chunks) { [{ text: "一つ目。", pause: :short }] }
      let(:wav_dir) { File.join(work_dir, "check") }
      let(:commands) { [] }

      before do
        allow(Open3).to receive(:popen3) do |*cmd|
          commands << cmd
          File.write(cmd[cmd.index("--out") + 1], "fake wav")
          [StringIO.new, StringIO.new, StringIO.new, fake_wait_thr(success_status)]
        end
      end

      it "does not pass --speed when unset" do
        synth.synthesize_wavs(chunks, wav_dir)

        expect(commands.first).not_to include("--speed")
      end

      it "passes the configured value as --speed" do
        allow(Config.voicepeak).to receive(:speed).and_return(110)

        synth.synthesize_wavs(chunks, wav_dir)

        expect(commands.first.each_cons(2)).to include(["--speed", "110"])
      end

      it "synthesizes again instead of reusing a wav made at another speed" do
        default_speed_path = synth.synthesize_wavs(chunks, wav_dir)
        allow(Config.voicepeak).to receive(:speed).and_return(110)

        faster_path = synth.synthesize_wavs(chunks, wav_dir)

        expect(faster_path).not_to eq(default_speed_path)
        expect(commands.size).to eq(2)
      end
    end
  end

  describe "#concat_to_mp3" do
    let(:synth) { described_class.new(work_dir: work_dir, episode: episode) }
    let(:wav_paths) { %w[0000.wav 0001.wav 0002.wav] }
    let(:output) { File.join(work_dir, "voice.mp3") }
    let(:silence_durations) { [] }

    before do
      allow(Open3).to receive(:capture3) do |*cmd|
        silence_durations << cmd[cmd.index("-t") + 1] if cmd.first == "ffmpeg" && cmd.include?("anullsrc=r=48000:cl=mono")
        ["", "", success_status]
      end
    end

    it "generates short/mid/long silence upfront regardless of which pauses actually occur" do
      synth.send(:concat_to_mp3, wav_paths, [:short, :mid, :long], output)

      expect(silence_durations.map(&:to_f)).to contain_exactly(0.4, 1.0, 2.0)
    end

    it "writes a concat list where each wav's following silence matches its pause kind, with none after the last wav" do
      captured_lines = nil
      # concat リストは concat_to_mp3 の ensure で unlink される前提のスタブなので、
      # ffmpeg concat 呼び出し(=リスト書き込み完了直後)のタイミングで内容を読み取っておく。
      allow(Open3).to receive(:capture3) do |*cmd|
        if cmd.first == "ffmpeg" && cmd.include?("concat")
          list_path = cmd[cmd.index("-i") + 1]
          captured_lines = File.readlines(list_path).map(&:strip)
        end
        ["", "", success_status]
      end

      synth.send(:concat_to_mp3, wav_paths, [:short, :mid, :long], output)

      # wav_paths.size 個の wav 行と、最後を除く2個分の無音行(mid, long)で計5行。
      expect(captured_lines.size).to eq(5)
      expect(captured_lines.last).to include("0002.wav")
    end
  end
end
