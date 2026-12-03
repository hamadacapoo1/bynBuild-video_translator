package com.example.video_translator

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

/** خدمة أمامية تُبقي التطبيق (والمعالج) شغّالًا أثناء الترجمة/التحميل وهو في الخلفية. */
class ProgressService : Service() {
    companion object {
        const val ID = 4201
        const val DONE_ID = 4202
        private const val CH = "progress"
        private const val CH_DONE = "done"

        @Volatile var running = false
        /** يُضبط عند ضغط "إلغاء" في الإشعار أو من الواجهة، ويقرؤه حارق الترجمة. */
        @Volatile var cancelBurn = false
        const val ACTION_CANCEL_BURN = "cancel_burn"

        private fun nm(ctx: Context) = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        private fun openApp(ctx: Context): PendingIntent? {
            val i = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName) ?: return null
            return PendingIntent.getActivity(ctx, 0, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }

        private fun builder(ctx: Context, ch: String, name: String, importance: Int): Notification.Builder {
            return if (Build.VERSION.SDK_INT >= 26) {
                val m = nm(ctx)
                if (m.getNotificationChannel(ch) == null) {
                    m.createNotificationChannel(NotificationChannel(ch, name, importance))
                }
                Notification.Builder(ctx, ch)
            } else {
                @Suppress("DEPRECATION") Notification.Builder(ctx)
            }
        }

        /** pct: 0..100 أو -1 لشريط غير محدد. */
        fun build(ctx: Context, title: String, text: String, pct: Int, cancelable: Boolean = false): Notification {
            val b = builder(ctx, CH, "تقدم الترجمة", NotificationManager.IMPORTANCE_LOW)
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setContentTitle(title)
                .setContentText(text)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
            openApp(ctx)?.let { b.setContentIntent(it) }
            if (pct in 0..100) b.setProgress(100, pct, false) else b.setProgress(0, 0, true)
            if (cancelable) {
                val ci = Intent(ctx, ProgressService::class.java).setAction(ACTION_CANCEL_BURN)
                val cp = PendingIntent.getService(ctx, 1, ci, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
                @Suppress("DEPRECATION")
                b.addAction(android.R.drawable.ic_menu_close_clear_cancel, "إلغاء", cp)
            }
            return b.build()
        }

        fun notifyUpdate(ctx: Context, title: String, text: String, pct: Int, cancelable: Boolean = false) {
            try { nm(ctx).notify(ID, build(ctx, title, text, pct, cancelable)) } catch (_: Throwable) {}
        }

        fun notifyDone(ctx: Context, title: String, text: String) {
            try {
                val b = builder(ctx, CH_DONE, "اكتمال العمليات", NotificationManager.IMPORTANCE_DEFAULT)
                    .setSmallIcon(android.R.drawable.stat_sys_download_done)
                    .setContentTitle(title)
                    .setContentText(text)
                    .setAutoCancel(true)
                openApp(ctx)?.let { b.setContentIntent(it) }
                nm(ctx).notify(DONE_ID, b.build())
            } catch (_: Throwable) {}
        }
    }

    private var wl: PowerManager.WakeLock? = null

    override fun onCreate() {
        super.onCreate()
        running = true
        try {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wl = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "video_translator:work").apply {
                setReferenceCounted(false)
                acquire(5 * 60 * 60 * 1000L) // حدّ أمان 5 ساعات
            }
        } catch (_: Throwable) {}
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_CANCEL_BURN) {
            cancelBurn = true
            return START_NOT_STICKY
        }
        val n = build(
            this,
            intent?.getStringExtra("title") ?: "مترجم الفيديو",
            intent?.getStringExtra("text") ?: "",
            intent?.getIntExtra("pct", -1) ?: -1,
            intent?.getBooleanExtra("cancel", false) ?: false,
        )
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(ID, n)
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        running = false
        try { if (wl?.isHeld == true) wl?.release() } catch (_: Throwable) {}
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
