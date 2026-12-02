package com.example.video_translator

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors

private class NoAudioException : Exception()

private class WavSink(private val file: RandomAccessFile) {
    private val buf = ByteArray(1 shl 16)
    private var len = 0
    var bytes = 0L
        private set

    fun put(v: Float) {
        var x = (v * 32767f).toInt()
        if (x > 32767) x = 32767
        if (x < -32768) x = -32768
        buf[len++] = (x and 0xFF).toByte()
        buf[len++] = ((x shr 8) and 0xFF).toByte()
        if (len >= buf.size) flush()
    }

    fun flush() {
        if (len > 0) {
            file.write(buf, 0, len)
            bytes += len
            len = 0
        }
    }
}

class MainActivity : FlutterActivity() {
    private val worker = Executors.newSingleThreadExecutor()
    private val ui = Handler(Looper.getMainLooper())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "audio_extractor")
            .setMethodCallHandler { call, result ->
                if (call.method != "extract") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val path = call.argument<String>("path") ?: ""
                val start = call.argument<Double>("start") ?: 0.0
                val len = call.argument<Double>("len") ?: 300.0
                val out = call.argument<String>("out") ?: ""
                worker.execute {
                    try {
                        val total = extract(path, start, len, out)
                        ui.post { result.success(total) }
                    } catch (e: NoAudioException) {
                        ui.post { result.error("NO_AUDIO", "no audio track", null) }
                    } catch (e: Throwable) {
                        ui.post { result.error("FAIL", e.message ?: e.javaClass.simpleName, null) }
                    }
                }
            }
    }

    private fun header(dataLen: Long, rate: Int): ByteArray {
        val b = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
        b.put("RIFF".toByteArray()); b.putInt((36 + dataLen).toInt())
        b.put("WAVE".toByteArray()); b.put("fmt ".toByteArray())
        b.putInt(16); b.putShort(1); b.putShort(1)
        b.putInt(rate); b.putInt(rate * 2); b.putShort(2); b.putShort(16)
        b.put("data".toByteArray()); b.putInt(dataLen.toInt())
        return b.array()
    }

    /** يفك ترميز مقطع من صوت الفيديو إلى WAV أحادي 16kHz ويعيد المدة الكلية بالثواني. */
    private fun extract(path: String, startSec: Double, lenSec: Double, outPath: String): Double {
        val ex = MediaExtractor()
        val file = RandomAccessFile(outPath, "rw")
        var codec: MediaCodec? = null
        try {
            file.setLength(0)
            file.write(ByteArray(44))
            ex.setDataSource(path)

            var totalUs = 0L
            val audioTracks = ArrayList<Int>()
            for (i in 0 until ex.trackCount) {
                val f = ex.getTrackFormat(i)
                if (f.containsKey(MediaFormat.KEY_DURATION)) {
                    val d = try { f.getLong(MediaFormat.KEY_DURATION) } catch (e: Exception) { 0L }
                    if (d > totalUs) totalUs = d
                }
                if ((f.getString(MediaFormat.KEY_MIME) ?: "").startsWith("audio/")) audioTracks.add(i)
            }
            if (audioTracks.isEmpty()) throw NoAudioException()

            var format: MediaFormat? = null
            var track = -1
            for (i in audioTracks) {
                val f = ex.getTrackFormat(i)
                var c: MediaCodec? = null
                try {
                    c = MediaCodec.createDecoderByType(f.getString(MediaFormat.KEY_MIME)!!)
                    c.configure(f, null, null, 0)
                    c.start()
                    codec = c; format = f; track = i
                    break
                } catch (e: Exception) {
                    try { c?.release() } catch (_: Exception) {}
                }
            }
            val dec = codec ?: throw IllegalStateException("no decoder for audio codec")
            val fmt = format!!
            ex.selectTrack(track)

            val startUs = (startSec * 1_000_000).toLong()
            val endUs = ((startSec + lenSec) * 1_000_000).toLong()
            if (startUs > 0) ex.seekTo(startUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)

            var srcRate = if (fmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) fmt.getInteger(MediaFormat.KEY_SAMPLE_RATE) else 44100
            var ch = if (fmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) fmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT) else 2
            var isFloat = false
            val target = 16000
            val sink = WavSink(file)
            var phase = 0
            var acc = 0f
            var n = 0
            var last = 0f

            val info = MediaCodec.BufferInfo()
            var inDone = false
            var outDone = false
            var reached = false
            var idle = 0

            while (!outDone) {
                if (!inDone) {
                    val ii = dec.dequeueInputBuffer(10_000)
                    if (ii >= 0) {
                        val ib = dec.getInputBuffer(ii)!!
                        val t = ex.sampleTime
                        val size = if (t < 0) -1 else ex.readSampleData(ib, 0)
                        if (size < 0 || t > endUs + 1_000_000) {
                            dec.queueInputBuffer(ii, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inDone = true
                        } else {
                            dec.queueInputBuffer(ii, 0, size, t, 0)
                            ex.advance()
                        }
                    }
                }

                val oi = dec.dequeueOutputBuffer(info, 10_000)
                if (oi >= 0) {
                    idle = 0
                    val bb = dec.getOutputBuffer(oi)
                    if (bb != null && info.size > 0 && !reached) {
                        bb.position(info.offset)
                        bb.limit(info.offset + info.size)
                        bb.order(ByteOrder.nativeOrder())
                        val usPerFrame = 1_000_000.0 / srcRate
                        val bytesPer = if (isFloat) 4 else 2
                        val frames = info.size / (bytesPer * ch)
                        val bufStart = info.presentationTimeUs
                        if (bufStart >= endUs) {
                            reached = true
                        } else {
                            val from = if (bufStart < startUs) Math.ceil((startUs - bufStart) / usPerFrame).toInt() else 0
                            var to = frames
                            val maxFrames = Math.ceil((endUs - bufStart) / usPerFrame).toInt()
                            if (maxFrames < to) { to = maxFrames; reached = true }
                            val sb = if (isFloat) null else bb.asShortBuffer()
                            val fb = if (isFloat) bb.asFloatBuffer() else null
                            for (f in from until to) {
                                var sum = 0f
                                for (c in 0 until ch) {
                                    val idx = f * ch + c
                                    sum += if (fb != null) fb.get(idx) else sb!!.get(idx) / 32768f
                                }
                                acc += sum / ch
                                n++
                                phase += target
                                while (phase >= srcRate) {
                                    phase -= srcRate
                                    val v = if (n > 0) acc / n else last
                                    last = v
                                    acc = 0f
                                    n = 0
                                    sink.put(v)
                                }
                            }
                        }
                    }
                    dec.releaseOutputBuffer(oi, false)
                    if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0 || reached) outDone = true
                } else if (oi == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val of = dec.outputFormat
                    if (of.containsKey(MediaFormat.KEY_SAMPLE_RATE)) srcRate = of.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                    if (of.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) ch = of.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                    isFloat = Build.VERSION.SDK_INT >= 24 &&
                        of.containsKey(MediaFormat.KEY_PCM_ENCODING) &&
                        of.getInteger(MediaFormat.KEY_PCM_ENCODING) == AudioFormat.ENCODING_PCM_FLOAT
                } else if (oi == MediaCodec.INFO_TRY_AGAIN_LATER) {
                    idle++
                    if (inDone && idle > 300) outDone = true
                }
            }

            sink.flush()
            file.seek(0)
            file.write(header(sink.bytes, target))
            return totalUs / 1_000_000.0
        } finally {
            try { codec?.stop() } catch (_: Exception) {}
            try { codec?.release() } catch (_: Exception) {}
            try { ex.release() } catch (_: Exception) {}
            try { file.close() } catch (_: Exception) {}
        }
    }
}
