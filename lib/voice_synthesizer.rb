# frozen_string_literal: true

require "open3"
require "tempfile"
require "fileutils"
require "digest"
require_relative "internal/config"
require_relative "internal/command_error"
require_relative "internal/episode_logger"

class VoiceSynthesizer
  class SynthesisError < RuntimeError; end

  NARRATOR = "Miyamai Moca"

  # VOICEPEAK の 1 回あたり合成できる文字数の上限。
  MAX_CHARS = 140

  # tts_script 中の話題転換マーカー（format.prompt.erb が挿入）。TEXT_WITH_FOLLOWING_TAG
  # は本文を「テキスト片, 直後のタグ名(無ければnil)」の組として非貪欲に繰り返し切り出す。
  INTERVAL_TAG = /\[interval:(mid|long)\]/
  TEXT_WITH_FOLLOWING_TAG = /(.*?)(?:#{INTERVAL_TAG}|\z)/m

  # work/ に作る回ごとの中間ファイル/ディレクトリの glob パターン（clean 対象のみ）。
  def self.work_globs(work_dir)
    %w[wav_* voice_*.mp3].map { |pat| File.join(work_dir, pat) }
  end

  # @param episode [Episode] 番組コンテキスト（中間ファイル名の date_tag/slot に使う）
  def initialize(work_dir:, episode:)
    @work_dir = work_dir
    @slot = episode.slot
    @date_tag = episode.date_tag
  end

  # 台本テキストを合成し、生成した mp3 のパスを返す。既に voice_path があれば
  # VOICEPEAK を起動せず再利用する。
  def synthesize(script_path)
    if File.exist?(voice_path)
      warn "voice: #{voice_path} (skip synthesis, already exists)"
      return voice_path
    end

    abort "VOICEPEAK not found: #{voicepeak_bin}" unless File.executable?(voicepeak_bin)

    chunks = split_chunks(File.read(script_path))
    abort "empty script: #{script_path}" if chunks.empty?

    warn "narrator: #{NARRATOR} / chunks: #{chunks.size}"

    wav_dir = File.join(@work_dir, "wav_#{@date_tag}_#{@slot}")
    wav_paths = synthesize_wavs(chunks, wav_dir)

    concat_to_mp3(wav_paths, chunks.map { |c| c[:pause] }, voice_path)
    FileUtils.rm_rf(wav_dir)

    warn "voice: #{voice_path}"
    voice_path
  end

  def synthesize_wavs(chunks, wav_dir)
    FileUtils.mkdir_p(wav_dir)

    chunks.each_with_index.map do |chunk, i|
      path = wav_chunk_path(wav_dir, i, chunk[:text])
      if File.size?(path)
        warn "  [#{i + 1}/#{chunks.size}] skip (already synthesized)"
        next path
      end

      warn "  [#{i + 1}/#{chunks.size}] #{chunk[:text][0, 30]}"
      synthesize_chunk(chunk[:text], path)
      sleep interval_sec unless i == chunks.size - 1
      path
    end
  end

  # 台本を合成単位のチャンクに分割する。戻り値は { text:, pause: } の配列。
  def split_chunks(script)
    normalized = script.gsub(/\r\n?/, "\n")

    text_and_pause = normalized.scan(TEXT_WITH_FOLLOWING_TAG)
      .map { |text, tag| [text, tag&.to_sym] }
    text_and_pause.pop if text_and_pause.last == ["", nil]

    chunks = []
    text_and_pause.each do |text, pause|
      sentences = text.split(/(?<=。)/) # 「。」の直後で分割（句点は各文に残す）
        .map(&:strip)
        .reject(&:empty?)
        .flat_map { |sentence| split_long_sentence(sentence) }
      next if sentences.empty?

      sentences.each_with_index do |sentence, i|
        is_last = i == sentences.size - 1
        chunks << { text: sentence, pause: is_last ? (pause || :short) : :short }
      end
    end
    chunks
  end

  private

  def voice_path = File.join(@work_dir, "voice_#{@date_tag}_#{@slot}.mp3")

  def wav_chunk_path(wav_dir, index, text)
    digest = Digest::SHA256.hexdigest([text, speed].compact.join("\0"))[0, 8]
    File.join(wav_dir, format("%04d_%s.wav", index, digest))
  end

  def voicepeak_bin = Config.voicepeak.bin

  def speed = Config.voicepeak.speed

  # 各チャンク合成後に空ける秒数。
  def interval_sec = Config.voicepeak.interval_sec

  # 合成失敗時のリトライ回数と、指数バックオフの初期待機秒数。
  def max_retries = Config.voicepeak.max_retries
  def retry_base_sec = Config.voicepeak.retry_base_sec

  # 1チャンクの合成に許す最大秒数。超過したら kill してリトライへ回す。
  def timeout_sec = Config.voicepeak.timeout_sec

  # チャンク結合時に挟む無音の秒数（:short=通常の文区切り / :mid=[interval:mid]
  # 個々のニュースの切り替え / :long=[interval:long] カテゴリ・トピックの転換）。
  def chunk_gap_sec = Config.voicepeak.chunk_gap_sec
  def mid_pause_sec = Config.voicepeak.mid_pause_sec
  def long_pause_sec = Config.voicepeak.long_pause_sec

  # 1チャンクを WAV に合成する。失敗時は指数バックオフで max_retries 回まで再試行する。
  def synthesize_chunk(text, out_path)
    attempt = 0
    begin
      run_voicepeak(text, out_path)
    rescue SynthesisError => e
      attempt += 1
      raise if attempt > max_retries

      wait = retry_base_sec * (2**(attempt - 1))
      warn "    synthesis failed (attempt #{attempt}/#{max_retries}): #{e.message} / retry in #{wait}s"
      Internal::EpisodeLogger.record("voicepeak_chunk", attempt: attempt, error: e.message, retry_in_sec: wait)
      sleep wait
      retry
    end
  end

  # VOICEPEAK を1回起動してWAVを生成する。
  def run_voicepeak(text, out_path)
    succeeded = false
    start = Internal::EpisodeLogger.start_timer

    speed_args = speed ? ["--speed", speed.to_s] : []
    stdin, stdout, stderr, wait_thr = Open3.popen3(
      voicepeak_bin, "--narrator", NARRATOR, *speed_args, "--say", text, "--out", out_path,
      pgroup: true
    )
    stdin.close
    pgid = begin
      Process.getpgid(wait_thr.pid)
    rescue Errno::ESRCH
      raise SynthesisError, "VOICEPEAK exited immediately after launch (process already reaped)"
    end

    stdout_reader = Thread.new { stdout.read }
    stderr_reader = Thread.new { stderr.read }

    unless wait_thr.join(timeout_sec)
      Internal::EpisodeLogger.record("voicepeak_chunk",
        duration_sec: Internal::EpisodeLogger.elapsed_since(start), timed_out: true)
      raise SynthesisError, "VOICEPEAK did not respond within #{timeout_sec}s (treated as hang, killed)"
    end

    status = wait_thr.value
    out = stdout_reader.value
    err = stderr_reader.value
    Internal::EpisodeLogger.record("voicepeak_chunk", duration_sec: Internal::EpisodeLogger.elapsed_since(start),
      exit_code: status.exitstatus, stdout: out, stderr: err)

    raise SynthesisError, "VOICEPEAK synthesis failed: #{Internal::CommandError.tail(err)}" unless status.success?
    raise SynthesisError, "VOICEPEAK did not produce an audio file: #{out_path}" unless File.size?(out_path)

    succeeded = true
  ensure
    Thread.handle_interrupt(Object => :never) do
      kill_process_group(pgid) if pgid && wait_thr.alive?
    ensure
      stdout_reader&.kill
      stderr_reader&.kill
      stdout&.close
      stderr&.close
      FileUtils.rm_f(out_path) unless succeeded
    end
  end

  # プロセスグループを TERM → （残っていれば）KILL の順で終了させる。
  def kill_process_group(pgid)
    Process.kill("TERM", -pgid)
    sleep 0.5
    Process.kill("KILL", -pgid)
  rescue Errno::ESRCH, Errno::EPERM
    # 既に終了済み。何もしない。
  end

  # MAX_CHARS を超える1文を、読点（、）優先で MAX_CHARS 以内の断片に分ける。
  # 読点でも切れない場合は文字数で強制的に切る。
  def split_long_sentence(sentence)
    return [sentence] if sentence.length <= MAX_CHARS

    chunks = []
    buffer = +""
    sentence.split(/(?<=、)/).each do |part|
      if part.length > MAX_CHARS
        chunks << buffer unless buffer.empty?
        buffer = +""
        part.chars.each_slice(MAX_CHARS) { |slice| chunks << slice.join }
        next
      end

      if (buffer.length + part.length) > MAX_CHARS
        chunks << buffer
        buffer = +""
      end
      buffer << part
    end
    chunks << buffer unless buffer.empty?
    chunks
  end

  # 複数の WAV を ffmpeg の concat demuxer で1本に連結し、mp3 にエンコードする。
  # pauses は wav_paths と同じ長さの配列で、各チャンク直後の無音種類を表す
  # （末尾要素は無視。最後のチャンクの後には何も挟まない）。
  def concat_to_mp3(wav_paths, pauses, output)
    silence_files = generate_silence_set

    list = Tempfile.new(["concat", ".txt"])
    wav_paths.each_with_index do |p, i|
      list.puts("file '#{p}'")
      next if i == wav_paths.size - 1

      silence = silence_files[pauses[i]]
      list.puts("file '#{silence.path}'") if silence
    end
    list.close

    _out, err, status = Open3.capture3(
      "ffmpeg", "-y", "-f", "concat", "-safe", "0",
      "-i", list.path, "-c:a", "libmp3lame", "-q:a", "4", output
    )
    raise "ffmpeg concat failed: #{Internal::CommandError.tail(err)}" unless status.success?
  ensure
    list&.unlink
    silence_files&.each_value(&:unlink)
  end

  # :short/:mid/:long 用の無音 WAV を作る。秒数が0以下の種類はキー自体を持たない。
  def generate_silence_set
    { short: chunk_gap_sec, mid: mid_pause_sec, long: long_pause_sec }.filter_map do |kind, sec|
      next unless sec.positive?

      silence = Tempfile.new(["silence_#{kind}", ".wav"])
      silence.close
      generate_silence(silence.path, sec)
      [kind, silence]
    end.to_h
  end

  def generate_silence(out_path, duration_sec)
    _out, err, status = Open3.capture3(
      "ffmpeg", "-y", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono",
      "-t", duration_sec.to_s, out_path
    )
    raise "silence generation failed: #{Internal::CommandError.tail(err)}" unless status.success?
  end
end
