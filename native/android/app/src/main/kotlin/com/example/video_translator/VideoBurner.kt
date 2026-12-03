package com.example.video_translator

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.SurfaceTexture
import android.graphics.Typeface
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLExt
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.opengl.GLUtils
import android.opengl.Matrix
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import android.view.Surface
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit

class BurnCue(val s: Long, var e: Long, val t: String)

class BurnCancelled : Exception()

/**
 * يحرق الترجمة على صورة الفيديو:
 * فك ترميز الفيديو -> رسم الإطار + نص الترجمة بـ OpenGL -> ترميز H.264 -> نسخ الصوت كما هو إلى MP4.
 */
class VideoBurner(
    private val input: String,
    private val output: String,
    cuesIn: List<BurnCue>,
    private val onProgress: (Int) -> Unit,
    private val isCancelled: () -> Boolean,
    private val textColor: Int = Color.WHITE,
    private val bgColor: Int = Color.BLACK,
    private val bgAlpha: Int = 170,
) {
    private val cues: List<BurnCue> = cuesIn.sortedBy { it.s }.also { l ->
        for (i in 0 until l.size - 1) if (l[i].e > l[i + 1].s) l[i].e = l[i + 1].s
    }

    private var eglDisplay: EGLDisplay = EGL14.EGL_NO_DISPLAY
    private var eglContext: EGLContext = EGL14.EGL_NO_CONTEXT
    private var eglSurface: EGLSurface = EGL14.EGL_NO_SURFACE

    private val frameSem = Semaphore(0)
    private val identity = FloatArray(16).also { Matrix.setIdentityM(it, 0) }
    private val stMatrix = FloatArray(16)

    private var progOes = 0
    private var prog2d = 0
    private var overlayTex = 0

    private val vtxFull = floatBuf(floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f))
    private val texFull = floatBuf(floatArrayOf(0f, 0f, 1f, 0f, 0f, 1f, 1f, 1f))
    private val vtxOverlay = floatBuf(FloatArray(8))
    private val texOverlay = floatBuf(floatArrayOf(0f, 1f, 1f, 1f, 0f, 0f, 1f, 0f))

    private var muxer: MediaMuxer? = null
    private var enc: MediaCodec? = null
    private var started = false
    private var muxerStopped = false
    private var vOut = -1
    private var aOut = -1
    private var aFormat: MediaFormat? = null
    private val encInfo = MediaCodec.BufferInfo()

    private var cuePtr = 0
    private var shownIdx = -1

    private fun floatBuf(a: FloatArray): FloatBuffer =
        ByteBuffer.allocateDirect(a.size * 4).order(ByteOrder.nativeOrder()).asFloatBuffer().apply {
            put(a)
            position(0)
        }

    // ───────────── OpenGL ─────────────

    private val vs = "uniform mat4 uMVP;\n" +
        "uniform mat4 uTex;\n" +
        "attribute vec4 aPos;\n" +
        "attribute vec4 aTex;\n" +
        "varying vec2 vTex;\n" +
        "void main() { gl_Position = uMVP * aPos; vTex = (uTex * aTex).xy; }\n"

    private val fsOes = "#extension GL_OES_EGL_image_external : require\n" +
        "precision mediump float;\n" +
        "varying vec2 vTex;\n" +
        "uniform samplerExternalOES sTex;\n" +
        "void main() { gl_FragColor = texture2D(sTex, vTex); }\n"

    private val fs2d = "precision mediump float;\n" +
        "varying vec2 vTex;\n" +
        "uniform sampler2D sTex;\n" +
        "void main() { gl_FragColor = texture2D(sTex, vTex); }\n"

    private fun shader(type: Int, src: String): Int {
        val s = GLES20.glCreateShader(type)
        GLES20.glShaderSource(s, src)
        GLES20.glCompileShader(s)
        val ok = IntArray(1)
        GLES20.glGetShaderiv(s, GLES20.GL_COMPILE_STATUS, ok, 0)
        if (ok[0] == 0) throw RuntimeException("GL shader: " + GLES20.glGetShaderInfoLog(s))
        return s
    }

    private fun program(fs: String): Int {
        val p = GLES20.glCreateProgram()
        GLES20.glAttachShader(p, shader(GLES20.GL_VERTEX_SHADER, vs))
        GLES20.glAttachShader(p, shader(GLES20.GL_FRAGMENT_SHADER, fs))
        GLES20.glLinkProgram(p)
        val ok = IntArray(1)
        GLES20.glGetProgramiv(p, GLES20.GL_LINK_STATUS, ok, 0)
        if (ok[0] == 0) throw RuntimeException("GL link failed")
        return p
    }

    private fun setupEgl(surface: Surface) {
        eglDisplay = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        val ver = IntArray(2)
        EGL14.eglInitialize(eglDisplay, ver, 0, ver, 1)
        val attrs = intArrayOf(
            EGL14.EGL_RED_SIZE, 8,
            EGL14.EGL_GREEN_SIZE, 8,
            EGL14.EGL_BLUE_SIZE, 8,
            EGL14.EGL_ALPHA_SIZE, 8,
            EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
            0x3142, 1, // EGL_RECORDABLE_ANDROID
            EGL14.EGL_NONE,
        )
        val cfgs = arrayOfNulls<EGLConfig>(1)
        val n = IntArray(1)
        EGL14.eglChooseConfig(eglDisplay, attrs, 0, cfgs, 0, 1, n, 0)
        if (n[0] == 0 || cfgs[0] == null) throw RuntimeException("EGL config not found")
        val ctxAttrs = intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE)
        eglContext = EGL14.eglCreateContext(eglDisplay, cfgs[0], EGL14.EGL_NO_CONTEXT, ctxAttrs, 0)
        eglSurface = EGL14.eglCreateWindowSurface(eglDisplay, cfgs[0], surface, intArrayOf(EGL14.EGL_NONE), 0)
        if (!EGL14.eglMakeCurrent(eglDisplay, eglSurface, eglSurface, eglContext)) {
            throw RuntimeException("eglMakeCurrent failed")
        }
    }

    private fun drawQuad(prog: Int, pos: FloatBuffer, tex: FloatBuffer, texMat: FloatArray, target: Int, texId: Int) {
        GLES20.glUseProgram(prog)
        val aPos = GLES20.glGetAttribLocation(prog, "aPos")
        val aTex = GLES20.glGetAttribLocation(prog, "aTex")
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(target, texId)
        GLES20.glUniform1i(GLES20.glGetUniformLocation(prog, "sTex"), 0)
        GLES20.glUniformMatrix4fv(GLES20.glGetUniformLocation(prog, "uMVP"), 1, false, identity, 0)
        GLES20.glUniformMatrix4fv(GLES20.glGetUniformLocation(prog, "uTex"), 1, false, texMat, 0)
        pos.position(0)
        tex.position(0)
        GLES20.glEnableVertexAttribArray(aPos)
        GLES20.glVertexAttribPointer(aPos, 2, GLES20.GL_FLOAT, false, 8, pos)
        GLES20.glEnableVertexAttribArray(aTex)
        GLES20.glVertexAttribPointer(aTex, 2, GLES20.GL_FLOAT, false, 8, tex)
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        GLES20.glDisableVertexAttribArray(aPos)
        GLES20.glDisableVertexAttribArray(aTex)
    }

    // ───────────── نص الترجمة ─────────────

    private fun renderBitmap(text: String, dispW: Int, dispH: Int): Bitmap {
        val paint = TextPaint(Paint.ANTI_ALIAS_FLAG)
        paint.color = Color.rgb(Color.red(textColor), Color.green(textColor), Color.blue(textColor))
        if (bgAlpha < 120) paint.setShadowLayer((dispH * 0.045f).coerceAtLeast(16f) * 0.12f, 0f, 0f, Color.BLACK)
        paint.typeface = Typeface.DEFAULT_BOLD
        paint.textSize = (dispH * 0.045f).coerceAtLeast(16f)
        val maxW = (dispW * 0.88f).toInt().coerceAtLeast(40)
        val layout = StaticLayout.Builder.obtain(text, 0, text.length, paint, maxW)
            .setAlignment(Layout.Alignment.ALIGN_CENTER)
            .setLineSpacing(0f, 1.1f)
            .build()
        var tw = 0f
        for (i in 0 until layout.lineCount) tw = maxOf(tw, layout.getLineWidth(i))
        val pad = paint.textSize * 0.4f
        val w = (tw + pad * 2).toInt().coerceAtLeast(2)
        val h = (layout.height + pad * 2).toInt().coerceAtLeast(2)
        val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)
        if (bgAlpha > 0) {
            val bg = Paint(Paint.ANTI_ALIAS_FLAG)
            bg.color = Color.argb(bgAlpha, Color.red(bgColor), Color.green(bgColor), Color.blue(bgColor))
            c.drawRoundRect(0f, 0f, w.toFloat(), h.toFloat(), pad, pad, bg)
        }
        c.translate(w / 2f - maxW / 2f, pad)
        layout.draw(c)
        return bmp
    }

    private fun uploadOverlay(i: Int, outW: Int, outH: Int, rot: Int) {
        val dispW = if (rot % 180 == 0) outW else outH
        val dispH = if (rot % 180 == 0) outH else outW
        val bmp = renderBitmap(cues[i].t, dispW, dispH)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, overlayTex)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        GLUtils.texImage2D(GLES20.GL_TEXTURE_2D, 0, bmp, 0)

        val hw = bmp.width.toFloat() / dispW
        val y0 = -1f + 2f * 0.06f
        val y1 = y0 + 2f * bmp.height.toFloat() / dispH
        bmp.recycle()

        // زوايا المستطيل في فضاء العرض: أسفل-يسار، أسفل-يمين، أعلى-يسار، أعلى-يمين
        val pts = floatArrayOf(-hw, y0, hw, y0, -hw, y1, hw, y1)
        val out = FloatArray(8)
        for (k in 0 until 4) {
            val xd = pts[2 * k]
            val yd = pts[2 * k + 1]
            // الإطار المرمَّز يُدوَّر rot درجة عند العرض، فندوّر النص بالعكس ليظهر معتدلًا
            when (rot) {
                90 -> { out[2 * k] = -yd; out[2 * k + 1] = xd }
                180 -> { out[2 * k] = -xd; out[2 * k + 1] = -yd }
                270 -> { out[2 * k] = yd; out[2 * k + 1] = -xd }
                else -> { out[2 * k] = xd; out[2 * k + 1] = yd }
            }
        }
        vtxOverlay.position(0)
        vtxOverlay.put(out)
        vtxOverlay.position(0)
    }

    private fun activeCue(t: Long): Int {
        if (cues.isEmpty()) return -1
        while (cuePtr + 1 < cues.size && cues[cuePtr + 1].s <= t) cuePtr++
        val c = cues[cuePtr]
        return if (c.s <= t && t < c.e) cuePtr else -1
    }

    private fun drawFrame(oesTex: Int, ptsUs: Long, outW: Int, outH: Int, rot: Int) {
        GLES20.glViewport(0, 0, outW, outH)
        GLES20.glClearColor(0f, 0f, 0f, 1f)
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
        GLES20.glDisable(GLES20.GL_BLEND)
        drawQuad(progOes, vtxFull, texFull, stMatrix, GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTex)
        val idx = activeCue(ptsUs)
        if (idx >= 0) {
            if (idx != shownIdx) {
                uploadOverlay(idx, outW, outH, rot)
                shownIdx = idx
            }
            GLES20.glEnable(GLES20.GL_BLEND)
            GLES20.glBlendFunc(GLES20.GL_ONE, GLES20.GL_ONE_MINUS_SRC_ALPHA)
            drawQuad(prog2d, vtxOverlay, texOverlay, identity, GLES20.GL_TEXTURE_2D, overlayTex)
        }
    }

    // ───────────── الترميز والدمج ─────────────

    private fun drain(eos: Boolean) {
        val e = enc!!
        val m = muxer!!
        var spins = 0
        while (true) {
            val i = e.dequeueOutputBuffer(encInfo, if (eos) 10_000L else 0L)
            when {
                i == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                    if (!eos || ++spins > 1000) return
                }
                i == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    vOut = m.addTrack(e.outputFormat)
                    aFormat?.let { aOut = m.addTrack(it) }
                    m.start()
                    started = true
                }
                i >= 0 -> {
                    val buf = e.getOutputBuffer(i)!!
                    if ((encInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) encInfo.size = 0
                    if (encInfo.size > 0 && started) {
                        buf.position(encInfo.offset)
                        buf.limit(encInfo.offset + encInfo.size)
                        m.writeSampleData(vOut, buf, encInfo)
                    }
                    e.releaseOutputBuffer(i, false)
                    if ((encInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) return
                }
            }
        }
    }

    private fun copyAudio(aEx: MediaExtractor, track: Int) {
        aEx.selectTrack(track)
        val m = muxer!!
        val buf = ByteBuffer.allocate(1 shl 20)
        val info = MediaCodec.BufferInfo()
        while (true) {
            if (isCancelled()) throw BurnCancelled()
            buf.clear()
            val size = aEx.readSampleData(buf, 0)
            if (size < 0) break
            val flags = if ((aEx.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
            info.set(0, size, aEx.sampleTime, flags)
            m.writeSampleData(aOut, buf, info)
            aEx.advance()
        }
    }

    private fun intOf(f: MediaFormat, key: String, def: Int): Int {
        if (!f.containsKey(key)) return def
        return try {
            f.getInteger(key)
        } catch (ignored: Exception) {
            try { f.getFloat(key).toInt() } catch (ignored: Exception) { def }
        }
    }

    fun run() {
        val vEx = MediaExtractor()
        val aEx = MediaExtractor()
        var dec: MediaCodec? = null
        var decSurface: Surface? = null
        var encSurface: Surface? = null
        var st: SurfaceTexture? = null
        try {
            vEx.setDataSource(input)
            aEx.setDataSource(input)
            var vT = -1
            var aT = -1
            for (i in 0 until vEx.trackCount) {
                val mime = vEx.getTrackFormat(i).getString(MediaFormat.KEY_MIME) ?: ""
                if (vT < 0 && mime.startsWith("video/")) vT = i
                if (aT < 0 && mime.startsWith("audio/")) aT = i
            }
            if (vT < 0) throw IllegalStateException("الملف لا يحتوي على مسار فيديو")
            val vFmt = vEx.getTrackFormat(vT)
            val vMime = vFmt.getString(MediaFormat.KEY_MIME)!!

            if (aT >= 0) {
                val af = aEx.getTrackFormat(aT)
                val am = af.getString(MediaFormat.KEY_MIME) ?: ""
                val ok = am == "audio/mp4a-latm" || (Build.VERSION.SDK_INT >= 29 && am == "audio/opus")
                if (!ok) throw IllegalStateException("صيغة الصوت ($am) غير مدعومة للحفظ داخل ملف MP4")
                aFormat = af
            }

            val w = intOf(vFmt, MediaFormat.KEY_WIDTH, 0)
            val h = intOf(vFmt, MediaFormat.KEY_HEIGHT, 0)
            if (w <= 0 || h <= 0) throw IllegalStateException("تعذّر قراءة أبعاد الفيديو")
            var rot = ((intOf(vFmt, MediaFormat.KEY_ROTATION, 0) % 360) + 360) % 360
            if (rot % 90 != 0) rot = 0
            val fps = intOf(vFmt, MediaFormat.KEY_FRAME_RATE, 30).coerceIn(10, 60)
            val durUs = if (vFmt.containsKey(MediaFormat.KEY_DURATION)) {
                try { vFmt.getLong(MediaFormat.KEY_DURATION) } catch (ignored: Exception) { 0L }
            } else 0L

            val scale = minOf(1f, 1920f / maxOf(w, h))
            val outW = ((w * scale).toInt() / 2) * 2
            val outH = ((h * scale).toInt() / 2) * 2
            val bitrate = (outW.toLong() * outH * fps / 10).toInt().coerceIn(1_500_000, 16_000_000)

            val ef = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, outW, outH)
            ef.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            ef.setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
            ef.setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            ef.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
            val e = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            enc = e
            e.configure(ef, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            encSurface = e.createInputSurface()
            e.start()

            val mx = MediaMuxer(output, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            muxer = mx
            mx.setOrientationHint(rot)

            setupEgl(encSurface)
            progOes = program(fsOes)
            prog2d = program(fs2d)
            val tex = IntArray(2)
            GLES20.glGenTextures(2, tex, 0)
            val oesTex = tex[0]
            overlayTex = tex[1]
            GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTex)
            GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
            GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)

            st = SurfaceTexture(oesTex)
            st.setOnFrameAvailableListener({ frameSem.release() }, Handler(Looper.getMainLooper()))
            decSurface = Surface(st)

            val d = MediaCodec.createDecoderByType(vMime)
            dec = d
            d.configure(vFmt, decSurface, null, 0)
            d.start()
            vEx.selectTrack(vT)

            val info = MediaCodec.BufferInfo()
            var inDone = false
            var decDone = false
            var lastPct = -1
            while (!decDone) {
                if (isCancelled()) throw BurnCancelled()
                if (!inDone) {
                    val ii = d.dequeueInputBuffer(10_000)
                    if (ii >= 0) {
                        val ib = d.getInputBuffer(ii)!!
                        val size = vEx.readSampleData(ib, 0)
                        if (size < 0) {
                            d.queueInputBuffer(ii, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inDone = true
                        } else {
                            d.queueInputBuffer(ii, 0, size, vEx.sampleTime, 0)
                            vEx.advance()
                        }
                    }
                }
                val oi = d.dequeueOutputBuffer(info, 10_000)
                if (oi >= 0) {
                    val render = info.size > 0
                    d.releaseOutputBuffer(oi, render)
                    if (render) {
                        if (!frameSem.tryAcquire(3, TimeUnit.SECONDS)) {
                            throw RuntimeException("انتهت مهلة انتظار إطار الفيديو")
                        }
                        st.updateTexImage()
                        st.getTransformMatrix(stMatrix)
                        drawFrame(oesTex, info.presentationTimeUs, outW, outH, rot)
                        EGLExt.eglPresentationTimeANDROID(eglDisplay, eglSurface, info.presentationTimeUs * 1000L)
                        EGL14.eglSwapBuffers(eglDisplay, eglSurface)
                        drain(false)
                        if (durUs > 0) {
                            val pct = ((info.presentationTimeUs * 100) / durUs).toInt().coerceIn(0, 99)
                            if (pct != lastPct) {
                                lastPct = pct
                                onProgress(pct)
                            }
                        }
                    }
                    if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) decDone = true
                }
            }

            e.signalEndOfInputStream()
            drain(true)
            if (!started) throw IllegalStateException("فشل ترميز الفيديو")
            if (aT >= 0) copyAudio(aEx, aT)
            mx.stop()
            muxerStopped = true
            onProgress(100)
        } finally {
            try { dec?.stop() } catch (ignored: Exception) {}
            try { dec?.release() } catch (ignored: Exception) {}
            try { enc?.stop() } catch (ignored: Exception) {}
            try { enc?.release() } catch (ignored: Exception) {}
            try { st?.release() } catch (ignored: Exception) {}
            try { decSurface?.release() } catch (ignored: Exception) {}
            try { encSurface?.release() } catch (ignored: Exception) {}
            try { if (started && !muxerStopped) muxer?.stop() } catch (ignored: Exception) {}
            try { muxer?.release() } catch (ignored: Exception) {}
            try { vEx.release() } catch (ignored: Exception) {}
            try { aEx.release() } catch (ignored: Exception) {}
            if (eglDisplay != EGL14.EGL_NO_DISPLAY) {
                try {
                    EGL14.eglMakeCurrent(eglDisplay, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
                    EGL14.eglDestroySurface(eglDisplay, eglSurface)
                    EGL14.eglDestroyContext(eglDisplay, eglContext)
                    EGL14.eglReleaseThread()
                    EGL14.eglTerminate(eglDisplay)
                } catch (ignored: Exception) {}
            }
        }
    }
}
