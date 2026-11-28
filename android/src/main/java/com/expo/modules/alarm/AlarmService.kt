package com.expo.modules.alarm

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.Handler
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import com.expo.modules.alarm.receivers.AlarmReceiver
import expo.modules.alarm.ExpoAlarmModule

class AlarmService : Service() {
    companion object {
        // Must match the channel ID used by the JS layer for consistency
        private const val CHANNEL_ID = "alarms"
        private const val CHANNEL_NAME = "Alarms"
        private const val NOTIFICATION_ID = 1

        // Deterministic notification ID to avoid hashCode collisions
        fun notificationIdFor(identifier: String): Int {
            var hash = 1
            for (c in identifier) {
                hash = 31 * hash + c.code
            }
            return hash.coerceIn(0, Int.MAX_VALUE / 2)
        }
    }

    private var vibrator: Vibrator? = null
    private var mediaPlayer: MediaPlayer? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var originalRingerMode: Int = -1

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            "START_ALARM" -> {
                val identifier = intent.getStringExtra(AlarmReceiver.EXTRA_IDENTIFIER) ?: "default"
                val title = intent.getStringExtra(AlarmReceiver.EXTRA_TITLE) ?: "Alarm"

                // Override silent/vibrate mode so alarm sound plays even in silent mode
                overrideRingerMode()

                // Acquire wake lock FIRST (must be class-level variable)
                acquireWakeLock()

                // Build notification BEFORE starting foreground/sound
                val notification = createServiceNotification(title, identifier)

                // Start foreground BEFORE playing sound (required on Android 14+)
                startForeground(NOTIFICATION_ID, notification)

                // Play alarm sound on main thread (MediaPlayer requires main thread on Android 14+)
                Handler(Looper.getMainLooper()).post {
                    android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_AUDIO)
                    playAlarmSound()
                }

                startVibration()

                // Launch AlarmActivity for fullscreen wake behavior on lock screen
                // FLAG_ACTIVITY_SHOW_WHEN_LOCKED = 0x10000000 (API 27+)
                // FLAG_ACTIVITY_TURN_SCREEN_ON = 0x20000000 (API 27+)
                val activityFlags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O_MR1) {
                        0x10000000 or 0x20000000
                    } else {
                        0
                    }
                val alarmActivityIntent = Intent(this, com.expo.modules.alarm.AlarmActivity::class.java).apply {
                    addFlags(activityFlags)
                    putExtra("identifier", identifier)
                    putExtra("title", title)
                    putExtra("body", "Alarm is ringing")
                }
                startActivity(alarmActivityIntent)

                // Notify React Native that alarm is firing
                expo.modules.alarm.ExpoAlarmModule.sendEvent("alarmTriggered", mapOf("identifier" to identifier))
            }
            "STOP_ALARM" -> {
                val identifier = intent.getStringExtra(AlarmReceiver.EXTRA_IDENTIFIER) ?: "default"
                stopAlarm(identifier)
            }
        }

        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? {
        return null
    }

    override fun onDestroy() {
        super.onDestroy()
        stopAlarmSound()
        stopVibration()
        restoreRingerMode()
    }

    private fun startVibration() {
        vibrator = getSystemService(VIBRATOR_SERVICE) as Vibrator
        if (vibrator?.hasVibrator() == true) {
            val pattern = longArrayOf(0, 500, 200, 500, 200, 500)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                vibrator?.vibrate(
                    VibrationEffect.createWaveform(pattern, 0)
                )
            } else {
                vibrator?.vibrate(pattern, 0)
            }
        }
    }

    private fun stopVibration() {
        vibrator?.cancel()
        vibrator = null
    }

   private fun acquireWakeLock() {
        try {
            val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
            // Use SCREEN_DIM_WAKE_LOCK instead of SCREEN_BRIGHT_WAKE_LOCK
            // to avoid instantly blasting the screen to full brightness.
            // We then ramp brightness up gradually via a 5-second animation.
            wakeLock = powerManager.newWakeLock(
                PowerManager.SCREEN_DIM_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
                "ExpoAlarm:wakelock"
            )
            wakeLock?.acquire(5 * 60 * 1000L) // 5 minute timeout
            android.util.Log.d("ExpoAlarm", "Wake lock acquired (SCREEN_DIM_WAKE_LOCK)")

            // Start gradual brightness ramp: dim (0.1) -> full (1.0) over 5 seconds
            startBrightnessRamp()
        } catch (e: Exception) {
            android.util.Log.w("ExpoAlarm", "Failed to acquire wake lock", e)
        }
    }

    private fun startBrightnessRamp() {
        // Brightness ramp is handled by AlarmActivity (which has access to the window).
        // The service just logs that the ramp is expected to start.
        android.util.Log.d("ExpoAlarm", "Brightness ramp will be handled by AlarmActivity")
    }

    private fun stopBrightnessRamp() {
        // No-op: brightness animation is managed by AlarmActivity
    }

    private fun overrideRingerMode() {
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            originalRingerMode = audioManager.ringerMode
            // Set to NORMAL to override silent/vibrate mode
            audioManager.ringerMode = AudioManager.RINGER_MODE_NORMAL
        } catch (e: Exception) {
            android.util.Log.w("ExpoAlarm", "Failed to override ringer mode", e)
        }
    }

    private fun restoreRingerMode() {
        try {
            if (originalRingerMode != -1) {
                val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
                audioManager.ringerMode = originalRingerMode
                originalRingerMode = -1
            }
        } catch (e: Exception) {
            android.util.Log.w("ExpoAlarm", "Failed to restore ringer mode", e)
        }
    }

    private fun playAlarmSound() {
        try {
            // Release any existing player first
            mediaPlayer?.stop()
            mediaPlayer?.release()
            mediaPlayer = null

            // Look for MP3 first (Android MediaPlayer supports MP3 natively, NOT CAF)
            // Try: alarm_sound.mp3 -> alarm.mp3 -> alarm_sound -> alarm
            val candidates = listOf("alarm_sound", "alarm")
            var resourceId = 0
            for (name in candidates) {
                val mp3Id = resources.getIdentifier(name + "_mp3", "raw", packageName)
                if (mp3Id != 0) {
                    resourceId = mp3Id
                    android.util.Log.d("ExpoAlarm", "Found alarm sound as MP3: ${name}_mp3")
                    break
                }
                val rawId = resources.getIdentifier(name, "raw", packageName)
                if (rawId != 0) {
                    // Verify it's actually playable (not .caf which Android doesn't support)
                    val res = resources.openRawResourceFd(rawId)
                    val header = ByteArray(4)
                    val fileInputStream = java.io.FileInputStream(res.fileDescriptor)
                    fileInputStream.read(header, 0, 4)
                    fileInputStream.close()
                    res.close()
                    // CAF files start with 'f' 'a' 'c' 'F' (0x66616346)
                    val isCaf = header[0].toInt() and 0xFF == 0x66 &&
                                header[1].toInt() and 0xFF == 0x61 &&
                                header[2].toInt() and 0xFF == 0x63 &&
                                header[3].toInt() and 0xFF == 0x46
                    if (!isCaf) {
                        resourceId = rawId
                        android.util.Log.d("ExpoAlarm", "Found alarm sound: $name")
                        break
                    } else {
                        android.util.Log.w("ExpoAlarm", "Skipping CAF file $name, Android MediaPlayer does not support CAF")
                    }
                }
            }
            if (resourceId == 0) {
                android.util.Log.e("ExpoAlarm", "Alarm sound resource not found (tried alarm_sound, alarm — no MP3 or playable format)")
                return
            }

            // Use MediaPlayer constructor with synchronous prepare()
            // DO NOT use prepareAsync() — the service may be killed by Doze mode
            // before async prepare completes, resulting in no sound on locked devices
            mediaPlayer = MediaPlayer().apply {
                setDataSource(applicationContext, Uri.parse("android.resource://$packageName/$resourceId"))
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_ALARM)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build()
                )
                setAudioStreamType(android.media.AudioManager.STREAM_ALARM)
                setVolume(1.0f, 1.0f)
                isLooping = true
                setOnPreparedListener { start() }
                prepare()
                android.util.Log.d("ExpoAlarm", "Alarm sound prepared and started (resourceId: $resourceId)")
            }
        } catch (e: Exception) {
            android.util.Log.e("ExpoAlarm", "Failed to play alarm sound", e)
        }
    }

    private fun stopAlarmSound() {
        try {
            // Release wake lock first
            wakeLock?.let {
                if (it.isHeld) {
                    it.release()
                }
                wakeLock = null
                android.util.Log.d("ExpoAlarm", "Wake lock released")
            }

            if (mediaPlayer != null) {
                if (mediaPlayer!!.isPlaying) {
                    mediaPlayer!!.stop()
                }
                mediaPlayer!!.release()
                mediaPlayer = null
                android.util.Log.d("ExpoAlarm", "Alarm sound stopped")
            }
        } catch (e: Exception) {
            android.util.Log.e("ExpoAlarm", "Failed to stop alarm sound", e)
        }
    }

    fun stopAlarm(identifier: String) {
        stopAlarmSound()
        stopVibration()
        restoreRingerMode()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(Service.STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf()

        // Notify React Native
        expo.modules.alarm.ExpoAlarmModule.sendEvent("alarmDismissed", mapOf("identifier" to identifier))

        // Clear firing state and mark as dismissed to prevent duplicate re-trigger
        val prefs = getSharedPreferences("ExpoAlarmModule", Context.MODE_PRIVATE)
        prefs.edit()
            .putBoolean("is_alarm_firing", false)
            .remove("firing_alarm_id")
            .putString("dismissed_alarm_id", identifier)
            .putLong("dismissed_alarm_time", System.currentTimeMillis())
            .apply()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val importance = NotificationManager.IMPORTANCE_MAX
            val channel = NotificationChannel(CHANNEL_ID, CHANNEL_NAME, importance).apply {
                description = "Channel for alarm notifications"
                enableLights(true)
                lightColor = android.graphics.Color.RED
                enableVibration(true)
                vibrationPattern = longArrayOf(0, 250, 250, 250)
                setLockscreenVisibility(android.app.Notification.VISIBILITY_PUBLIC)
                setBypassDnd(true)
                setShowBadge(false)
                // Do NOT set a sound here — the alarm sound is played by MediaPlayer in the service
                setSound(null, null)
            }

            val notificationManager = getSystemService(NotificationManager::class.java) as NotificationManager
            // Only create if it doesn't already exist (allows JS layer to create it too)
            if (notificationManager.getNotificationChannel(CHANNEL_ID) == null) {
                notificationManager.createNotificationChannel(channel)
            }
        }
    }

    private fun createServiceNotification(title: String, identifier: String): Notification {
        // PendingIntent to bring the app to foreground when notification is tapped
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra("alarm_firing", true)
        }
        val pendingLaunch = PendingIntent.getActivity(
            this,
            0,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        // PendingIntent to dismiss the alarm
        val dismissIntent = Intent(this, com.expo.modules.alarm.receivers.NotificationActionReceiver::class.java).apply {
            action = "DISMISS_ACTION"
            putExtra("identifier", identifier)
        }
        val pendingDismiss = PendingIntent.getBroadcast(
            this,
            0,
            dismissIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        // PendingIntent to launch AlarmActivity for fullscreen wake behavior
        val alarmActivityIntent = Intent(this, com.expo.modules.alarm.AlarmActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra("identifier", identifier)
            putExtra("title", title)
            putExtra("body", "Alarm is ringing")
        }
        val pendingAlarmActivity = PendingIntent.getActivity(
            this,
            0,
            alarmActivityIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_CANCEL_CURRENT
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(title)
            .setContentText("Alarm is ringing")
            .setSmallIcon(R.drawable.expo_alarm_icon)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setFullScreenIntent(pendingAlarmActivity, true)
            .setOngoing(true)
            .setContentIntent(pendingLaunch)
            .setAutoCancel(false)
            .addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                "Dismiss",
                pendingDismiss
            )
            .build()
    }
}
