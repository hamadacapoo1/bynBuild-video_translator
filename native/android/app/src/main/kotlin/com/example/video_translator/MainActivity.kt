package com.example.video_translator

import android.content.ContentValues
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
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
    /** بصمات SHA-256 لشهادات توقيع حزمة (مثبّتة أو ملف APK). */
    private fun certSet(info: android.content.pm.PackageInfo?, history: Boolean): Set<String> {
        if (info == null) return emptySet()
        val arr: Array<android.content.pm.Signature>? = if (Build.VERSION.SDK_INT >= 28) {
            val si = info.signingInfo
            if (si == null) null else if (history) si.signingCertificateHistory else si.apkContentsSigners
        } else {
            @Suppress("DEPRECATION")
            info.signatures
        }
        val md = java.security.MessageDigest.getInstance("SHA-256")
        return arr?.map { sg -> md.digest(sg.toByteArray()).joinToString("") { b -> "%02X".format(b) } }?.toSet()
            ?: emptySet()
    }

    /** يفحص ملف التحديث قبل التثبيت: "signature_mismatch" أو "downgrade" أو null إن كان سليمًا. */
    private fun checkUpdateApk(path: String): String? {
        return try {
            val flags = if (Build.VERSION.SDK_INT >= 28) android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES
            else @Suppress("DEPRECATION") android.content.pm.PackageManager.GET_SIGNATURES
            val neu = packageManager.getPackageArchiveInfo(path, flags) ?: return null
            val cur = packageManager.getPackageInfo(packageName, flags)
            val newCerts = certSet(neu, false)
            val curCerts = certSet(cur, true)
            if (newCerts.isNotEmpty() && curCerts.isNotEmpty() && newCerts.intersect(curCerts).isEmpty()) {
                return "signature_mismatch"
            }
            val newCode: Long = if (Build.VERSION.SDK_INT >= 28) neu.longVersionCode else @Suppress("DEPRECATION") neu.versionCode.toLong()
            val curCode: Long = if (Build.VERSION.SDK_INT >= 28) cur.longVersionCode else @Suppress("DEPRECATION") cur.versionCode.toLong()
            if (newCode < curCode) "downgrade" else null
        } catch (e: Throwable) {
            null // لو تعذّر الفحص نترك أندرويد يقرر
        }
    }

    private val worker = Executors.newSingleThreadExecutor()
    private val muxWorker = Executors.newSingleThreadExecutor()
    private val ui = Handler(Looper.getMainLooper())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        setupBurn(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "audio_extractor")
            .setMethodCallHandler { call, result ->
                if (call.method == "ig_cookies") {
                    try {
                        val cm = android.webkit.CookieManager.getInstance()
                        cm.flush()
                        result.success(cm.getCookie("https://www.instagram.com") ?: "")
                    } catch (e: Throwable) {
                        result.success("")
                    }
                    return@setMethodCallHandler
                }
                if (call.method == "ig_logout") {
                    try {
                        val cm = android.webkit.CookieManager.getInstance()
                        cm.removeAllCookies(null)
                        cm.flush()
                    } catch (e: Throwable) {}
                    result.success(null)
                    return@setMethodCallHandler
                }
                if (call.method == "install_apk") {
                    try {
                        val p = call.argument<String>("path") ?: ""
                        val f = File(p).canonicalFile
                        val base = cacheDir.canonicalFile
                        if (!f.exists() || !f.path.startsWith(base.path + File.separator)) {
                            result.error("APK", "ملف التحديث غير موجود", null)
                            return@setMethodCallHandler
                        }
                        if (Build.VERSION.SDK_INT >= 26 && !packageManager.canRequestPackageInstalls()) {
                            val st = android.content.Intent(
                                android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                android.net.Uri.parse("package:$packageName")
                            )
                            st.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(st)
                            result.success("need_permission")
                            return@setMethodCallHandler
                        }
                        val bad = checkUpdateApk(f.path)
                        if (bad != null) {
                            result.success(bad)
                            return@setMethodCallHandler
                        }
                        val b = android.net.Uri.Builder()
                            .scheme("content")
                            .authority("$packageName.fileprovider")
                            .appendPath("updates")
                        for (seg in f.relativeTo(base).path.split(File.separatorChar)) b.appendPath(seg)
                        val it2 = android.content.Intent(android.content.Intent.ACTION_VIEW)
                        it2.setDataAndType(b.build(), "application/vnd.android.package-archive")
                        it2.addFlags(
                            android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                android.content.Intent.FLAG_ACTIVITY_NEW_TASK
                        )
                        startActivity(it2)
                        result.success("ok")
                    } catch (e: Throwable) {
                        result.error("APK", e.message ?: e.javaClass.simpleName, null)
                    }
                    return@setMethodCallHandler
                }
                if (call.method == "save") {
                    val p = call.argument<String>("path") ?: ""
                    val n = call.argument<String>("name") ?: "video.mp4"
                    muxWorker.execute {
                        try {
                            val mime = if (n.endsWith(".webm", true)) "video/webm" else "video/mp4"
                            val where = publish(File(p), n, mime)
                            ui.post { result.success(where) }
                        } catch (e: Throwable) {
                            ui.post { result.error("SAVE", e.message ?: e.javaClass.simpleName, null) }
                        }
                    }
                    return@setMethodCallHandler
                }
                if (call.method == "mux") {
                    val v = call.argument<String>("video") ?: ""
                    val a = call.argument<String>("audio") ?: ""
                    val o = call.argument<String>("out") ?: ""
                    val webm = call.argument<Boolean>("webm") ?: false
                    muxWorker.execute {
                        try {
                            muxStreams(v, a, o, webm)
                            ui.post { result.success(o) }
                        } catch (e: Throwable) {
                            ui.post { result.error("MUX", e.message ?: e.javaClass.simpleName, null) }
                        }
                    }
                    return@setMethodCallHandler
                }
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

    // ───────────── دمج مسار الصورة مع مسار الصوت (جودات يوتيوب العالية) ─────────────
    private fun muxStreams(videoPath: String, audioPath: String, outPath: String, webm: Boolean) {
        if (webm && Build.VERSION.SDK_INT < 26) throw IllegalStateException("webm mux needs Android 8+")
        val vEx = MediaExtractor()
        val aEx = MediaExtractor()
        var muxer: MediaMuxer? = null
        var started = false
        try {
            vEx.setDataSource(videoPath)
            aEx.setDataSource(audioPath)
            fun pick(ex: MediaExtractor, prefix: String): Int {
                for (i in 0 until ex.trackCount) {
                    val m = ex.getTrackFormat(i).getString(MediaFormat.KEY_MIME) ?: ""
                    if (m.startsWith(prefix)) return i
                }
                return -1
            }
            val vt = pick(vEx, "video/")
            val at = pick(aEx, "audio/")
            if (vt < 0 || at < 0) throw IllegalStateException("track missing")
            vEx.selectTrack(vt)
            aEx.selectTrack(at)
            File(outPath).delete()
            val mx = MediaMuxer(
                outPath,
                if (webm) MediaMuxer.OutputFormat.MUXER_OUTPUT_WEBM else MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4
            )
            muxer = mx
            val vi = mx.addTrack(vEx.getTrackFormat(vt))
            val ai = mx.addTrack(aEx.getTrackFormat(at))
            mx.start()
            started = true
            val buf = ByteBuffer.allocate(8 shl 20)
            val info = MediaCodec.BufferInfo()
            var vDone = false
            var aDone = false
            while (!vDone || !aDone) {
                val useV = !vDone && (aDone || vEx.sampleTime <= aEx.sampleTime)
                val ex = if (useV) vEx else aEx
                val idx = if (useV) vi else ai
                buf.clear()
                val n = ex.readSampleData(buf, 0)
                if (n < 0) {
                    if (useV) vDone = true else aDone = true
                    continue
                }
                val key = (ex.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0
                info.set(0, n, ex.sampleTime, if (key) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
                mx.writeSampleData(idx, buf, info)
                ex.advance()
            }
        } finally {
            try { if (started) muxer?.stop() } catch (_: Throwable) {}
            try { muxer?.release() } catch (_: Throwable) {}
            vEx.release()
            aEx.release()
        }
    }

    // ───────────── حفظ الفيديو مع الترجمة المحروقة ─────────────
    @Volatile private var cancelBurn = false
    private val burnWorker = Executors.newSingleThreadExecutor()
    private lateinit var burnChannel: MethodChannel

    private fun setupBurn(engine: FlutterEngine) {
        burnChannel = MethodChannel(engine.dartExecutor.binaryMessenger, "video_burner")
        burnChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "cancel" -> {
                    cancelBurn = true
                    result.success(null)
                }
                "burn" -> {
                    val path = call.argument<String>("path") ?: ""
                    val name = call.argument<String>("name") ?: "video"
                    val raw = call.argument<List<Map<String, Any>>>("cues") ?: emptyList()
                    val textColor = call.argument<Number>("textColor")?.toInt() ?: -1
                    val bgColor = call.argument<Number>("bgColor")?.toInt() ?: -16777216
                    val bgAlpha = (((call.argument<Number>("bgOpacity")?.toDouble() ?: 0.67) * 255).toInt()).coerceIn(0, 255)
                    cancelBurn = false
                    burnWorker.execute {
                        val tmp = File(cacheDir, "burn_out.mp4")
                        try {
                            val cues = raw.map {
                                BurnCue(
                                    ((it["s"] as Number).toDouble() * 1_000_000).toLong(),
                                    ((it["e"] as Number).toDouble() * 1_000_000).toLong(),
                                    it["t"] as String,
                                )
                            }
                            var last = -1
                            VideoBurner(path, tmp.absolutePath, cues, { p ->
                                if (p != last) {
                                    last = p
                                    ui.post { burnChannel.invokeMethod("progress", p) }
                                }
                            }, { cancelBurn }, textColor, bgColor, bgAlpha).run()
                            val where = publish(tmp, "$name.mp4")
                            ui.post { result.success(where) }
                        } catch (e: BurnCancelled) {
                            ui.post { result.error("CANCELLED", "cancelled", null) }
                        } catch (e: Throwable) {
                            ui.post { result.error("FAIL", e.message ?: e.javaClass.simpleName, null) }
                        } finally {
                            tmp.delete()
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    /** ينسخ الفيديو الناتج إلى مجلد Movies/VideoTranslator ويعيد وصف المكان. */
    private fun publish(src: File, name: String, mime: String = "video/mp4"): String {
        if (Build.VERSION.SDK_INT >= 29) {
            val cv = ContentValues()
            cv.put(MediaStore.Video.Media.DISPLAY_NAME, name)
            cv.put(MediaStore.Video.Media.MIME_TYPE, mime)
            cv.put(MediaStore.Video.Media.RELATIVE_PATH, "Movies/VideoTranslator")
            cv.put(MediaStore.Video.Media.IS_PENDING, 1)
            val uri = contentResolver.insert(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, cv)
                ?: throw IllegalStateException("تعذّر إنشاء الملف في المعرض")
            contentResolver.openOutputStream(uri)!!.use { o -> src.inputStream().use { it.copyTo(o) } }
            val done = ContentValues()
            done.put(MediaStore.Video.Media.IS_PENDING, 0)
            contentResolver.update(uri, done, null, null)
            return "Movies/VideoTranslator/$name"
        }
        val dir = getExternalFilesDir(Environment.DIRECTORY_MOVIES) ?: filesDir
        dir.mkdirs()
        val f = File(dir, name)
        src.copyTo(f, overwrite = true)
        return f.absolutePath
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
                    try { c?.release() } catch (ignored: Exception) {}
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
            try { codec?.stop() } catch (ignored: Exception) {}
            try { codec?.release() } catch (ignored: Exception) {}
            try { ex.release() } catch (ignored: Exception) {}
            try { file.close() } catch (ignored: Exception) {}
        }
    }
}
