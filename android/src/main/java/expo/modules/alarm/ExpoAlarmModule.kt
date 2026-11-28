package expo.modules.alarm

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition
import com.expo.modules.alarm.AlarmService
import com.expo.modules.alarm.receivers.AlarmReceiver
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import android.os.Build
import java.util.*

class ExpoAlarmModule : Module() {
  companion object {
    const val PREFS_KEY = "ExpoAlarmModule"
    const val FIRING_KEY = "is_alarm_firing"
    const val FIRING_ALARM_ID_KEY = "firing_alarm_id"

    @Volatile
    var instance: ExpoAlarmModule? = null

    @Volatile
    private var eventEmitter: expo.modules.kotlin.events.EventEmitter? = null

    fun sendEvent(eventName: String, body: Map<String, Any?>) {
      val emitter = eventEmitter ?: run {
        android.util.Log.e("ExpoAlarm", "sendEvent: eventEmitter is null!")
        return
      }
      try {
        emitter.emit(eventName, body)
      } catch (e: Exception) {
        android.util.Log.e("ExpoAlarm", "sendEvent: exception: ${e.message}", e)
      }
    }
  }

  private val context: Context
    get() = appContext.reactContext ?: throw IllegalStateException("React context lost")

  private val alarmManager: AlarmManager
    get() = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager

  private val sharedPreferences: SharedPreferences
    get() = context.getSharedPreferences(PREFS_KEY, Context.MODE_PRIVATE)

  private val gson = Gson()

  private fun setFiringState(isFiring: Boolean, alarmId: String? = null) {
    val editor = sharedPreferences.edit()
    editor.putBoolean(FIRING_KEY, isFiring)
    if (alarmId != null) {
      editor.putString(FIRING_ALARM_ID_KEY, alarmId)
    } else {
      editor.remove(FIRING_ALARM_ID_KEY)
    }
    editor.apply()
  }

  private fun isFiring(): Boolean {
    return sharedPreferences.getBoolean(FIRING_KEY, false)
  }

  private fun getFiringAlarmId(): String? {
    return sharedPreferences.getString(FIRING_ALARM_ID_KEY, null)
  }

  override fun definition() = ModuleDefinition {
    Name("ExpoAlarm")

    Events("alarmTriggered", "alarmDismissed")

    OnCreate {
      instance = this@ExpoAlarmModule
      val emitter = appContext.eventEmitter(this@ExpoAlarmModule)
      eventEmitter = emitter
    }

    OnDestroy {
      instance = null
    }

    Function("isSupported") {
      true
    }

    // requestPermissionsAsync
    AsyncFunction("requestPermissionsAsync") {
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        val hasPermission = alarmManager.canScheduleExactAlarms()
        mapOf(
          "granted" to hasPermission,
          "canAskAgain" to !hasPermission
        )
      } else {
        mapOf(
          "granted" to true,
          "canAskAgain" to false
        )
      }
    }

    // getPermissionsAsync
    AsyncFunction("getPermissionsAsync") {
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        val hasPermission = alarmManager.canScheduleExactAlarms()
        mapOf(
          "granted" to hasPermission,
          "canAskAgain" to !hasPermission
        )
      } else {
        mapOf(
          "granted" to true,
          "canAskAgain" to false
        )
      }
    }

  // scheduleAlarmAsync
    AsyncFunction("scheduleAlarmAsync") { alarmData: Map<String, Any?> ->
      try {
        val identifier = alarmData["identifier"] as? String
          ?: throw Exception("Missing identifier")
        val title = alarmData["title"] as? String
          ?: throw Exception("Missing title")
        val body = alarmData["body"] as? String ?: ""
        val dateMillis = (alarmData["date"] as? Number)?.toLong()
          ?: throw Exception("Missing or invalid date")
        val repeating = alarmData["repeating"] as? Boolean ?: false
        val repeatInterval = (alarmData["repeatInterval"] as? Number)?.toLong()
        val sound = alarmData["sound"] as? String
        val enabled = alarmData["enabled"] as? Boolean ?: true

        android.util.Log.d("ExpoAlarm", "Scheduling alarm: $identifier at $dateMillis, repeating=$repeating, enabled=$enabled")

        // If the scheduled time is in the past, advance to the next day (only for non-repeating)
        val now = System.currentTimeMillis()
        var fireTime = dateMillis
        if (!repeating && fireTime <= now) {
          fireTime += 24 * 60 * 60 * 1000L
        }

        // Cancel existing alarm with same identifier
        cancelAlarmInternal(identifier)

        // Create alarm intent
        val intent = Intent(context, AlarmReceiver::class.java).apply {
          putExtra("identifier", identifier)
          putExtra("title", title)
          putExtra("body", body)
          putExtra("repeating", repeating)
          putExtra("repeatInterval", repeatInterval)
          putExtra("sound", sound)
        }

        val requestCode = (identifier.hashCode() and 0x7FFFFFFF)
        val pendingIntent = PendingIntent.getBroadcast(
          context,
          requestCode,
          intent,
          PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        // Check exact alarm permission
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && !alarmManager.canScheduleExactAlarms()) {
          android.util.Log.w("ExpoAlarm", "Exact alarm permission not granted, trying without exact alarm")
        }

        // Schedule alarm
        if (repeating && repeatInterval != null && repeatInterval > 0) {
          alarmManager.setRepeating(
            AlarmManager.RTC_WAKEUP,
            fireTime,
            repeatInterval,
            pendingIntent
          )
          android.util.Log.d("ExpoAlarm", "Scheduled repeating alarm: $identifier")
        } else {
          alarmManager.setExactAndAllowWhileIdle(
            AlarmManager.RTC_WAKEUP,
            fireTime,
            pendingIntent
          )
          android.util.Log.d("ExpoAlarm", "Scheduled one-shot alarm: $identifier")
        }

        // Store alarm info
        val alarmInfo = mapOf(
          "identifier" to identifier,
          "title" to title,
          "body" to body,
          "date" to fireTime,
          "repeating" to repeating,
          "repeatInterval" to repeatInterval,
          "sound" to sound,
          "enabled" to enabled
        )

        saveAlarmInfo(identifier, alarmInfo)
        android.util.Log.d("ExpoAlarm", "Alarm scheduled successfully: $identifier")
      } catch (e: Exception) {
        android.util.Log.e("ExpoAlarm", "scheduleAlarmAsync error: ${e.message}", e)
        throw e
      }
    }

    // cancelAlarmAsync
    AsyncFunction("cancelAlarmAsync") { identifier: String ->
      cancelAlarmInternal(identifier)
      // Also stop the AlarmService if it's currently firing
      val serviceIntent = Intent(context, AlarmService::class.java).apply {
        action = "STOP_ALARM"
        putExtra("identifier", identifier)
      }
      context.startService(serviceIntent)
      Unit
    }

    // cancelAllAlarmsAsync
    AsyncFunction("cancelAllAlarmsAsync") {
      val alarms = getAllStoredAlarms()
      for (alarmId in alarms.keys) {
        cancelAlarmInternal(alarmId)
      }
      clearAllAlarms()
    }

    // getAllAlarmsAsync
    AsyncFunction("getAllAlarmsAsync") {
      val alarms = getAllStoredAlarms()
      alarms.values.toList()
    }

    // getAlarmAsync
    AsyncFunction("getAlarmAsync") { identifier: String ->
      getStoredAlarmInfo(identifier) ?: mapOf<String, Any?>()
    }

    // hasAlarmAsync
    AsyncFunction("hasAlarmAsync") { identifier: String ->
      getStoredAlarmInfo(identifier) != null
    }

    // setAlarmEnabledAsync
    AsyncFunction("setAlarmEnabledAsync") { input: Map<String, Any?> ->
      val identifier = input["identifier"] as? String
      val enabled = input["enabled"] as? Boolean ?: false

      if (identifier == null) {
        throw Exception("Missing identifier")
      }

      val alarmInfo = getStoredAlarmInfo(identifier)
      if (alarmInfo == null) {
        throw Exception("Alarm with identifier '$identifier' not found")
      }

      if (enabled) {
        // Re-enable: cancel any existing pending intent first, then re-schedule
        cancelAlarmInternal(identifier)
        val title = alarmInfo["title"] as? String ?: ""
        val body = alarmInfo["body"] as? String ?: ""
        val dateMillis = (alarmInfo["date"] as? Number)?.toLong() ?: 0L
        val repeating = alarmInfo["repeating"] as? Boolean ?: false
        val repeatInterval = (alarmInfo["repeatInterval"] as? Number)?.toLong()
        val sound = alarmInfo["sound"] as? String

        // Create alarm intent
        val intent = Intent(context, AlarmReceiver::class.java).apply {
          putExtra("identifier", identifier)
          putExtra("title", title)
          putExtra("body", body)
          putExtra("repeating", repeating)
          putExtra("repeatInterval", repeatInterval)
          putExtra("sound", sound)
        }

        val requestCode = (identifier.hashCode() and 0x7FFFFFFF)
        val pendingIntent = PendingIntent.getBroadcast(
          context,
          requestCode,
          intent,
          PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        // Schedule alarm
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && !alarmManager.canScheduleExactAlarms()) {
          throw Exception("Exact alarm permission not granted")
        }

        if (repeating && repeatInterval != null) {
          alarmManager.setRepeating(
            AlarmManager.RTC_WAKEUP,
            dateMillis,
            repeatInterval,
            pendingIntent
          )
        } else {
          alarmManager.setExactAndAllowWhileIdle(
            AlarmManager.RTC_WAKEUP,
            dateMillis,
            pendingIntent
          )
        }

        // Update enabled flag in stored info
        val updatedInfo = alarmInfo.toMutableMap()
        updatedInfo["enabled"] = true
        saveAlarmInfo(identifier, updatedInfo)
      } else {
        // Disable: cancel the pending alarm but keep the stored alarm
        cancelAlarmInternal(identifier)
        val updatedInfo = alarmInfo.toMutableMap()
        updatedInfo["enabled"] = false
        saveAlarmInfo(identifier, updatedInfo)
      }
    }
  }

  private fun cancelAlarmInternal(identifier: String) {
    val intent = Intent(context, AlarmReceiver::class.java)
    val requestCode = (identifier.hashCode() and 0x7FFFFFFF)
    val pendingIntent = PendingIntent.getBroadcast(
      context,
      requestCode,
      intent,
      PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    )

    alarmManager.cancel(pendingIntent)
    removeStoredAlarmInfo(identifier)
  }

  private fun saveAlarmInfo(identifier: String, alarmInfo: Map<String, Any?>) {
    val editor = sharedPreferences.edit()
    val json = gson.toJson(alarmInfo)
    editor.putString("alarm_$identifier", json)
    editor.apply()
  }

  private fun getStoredAlarmInfo(identifier: String): Map<String, Any?>? {
    val json = sharedPreferences.getString("alarm_$identifier", null)
    return if (json != null) {
      val type = object : TypeToken<MutableMap<String, Any?>>() {}.type
      val alarmInfo: MutableMap<String, Any?> = gson.fromJson(json, type)

      // Fix Gson converting Long/Int to Double
      if (alarmInfo.containsKey("date") && alarmInfo["date"] is Double) {
        alarmInfo["date"] = (alarmInfo["date"] as Double).toLong()
      }
      if (alarmInfo.containsKey("repeatInterval") && alarmInfo["repeatInterval"] is Double) {
        alarmInfo["repeatInterval"] = (alarmInfo["repeatInterval"] as Double).toLong()
      }

      alarmInfo
    } else {
      null
    }
  }

  private fun removeStoredAlarmInfo(identifier: String) {
    val editor = sharedPreferences.edit()
    editor.remove("alarm_$identifier")
    editor.apply()
  }

  private fun getAllStoredAlarms(): Map<String, Map<String, Any?>> {
    val allEntries = sharedPreferences.all
    val alarms = mutableMapOf<String, Map<String, Any?>>()

    for ((key, value) in allEntries) {
      if (key.startsWith("alarm_") && value is String) {
        val identifier = key.removePrefix("alarm_")
        val type = object : TypeToken<Map<String, Any?>>() {}.type
        val alarmInfo: MutableMap<String, Any?> = gson.fromJson(value, type)

        // Ensure numeric types are Long for consistency
        if (alarmInfo["date"] is Double) {
          alarmInfo["date"] = (alarmInfo["date"] as Double).toLong()
        }
        if (alarmInfo["repeatInterval"] is Double) {
          alarmInfo["repeatInterval"] = (alarmInfo["repeatInterval"] as? Double)?.toLong()
        }

        alarms[identifier] = alarmInfo
      }
    }

    return alarms
  }

  private fun clearAllAlarms() {
    val editor = sharedPreferences.edit()
    val allEntries = sharedPreferences.all

    for (key in allEntries.keys) {
      if (key.startsWith("alarm_")) {
        editor.remove(key)
      }
    }

    editor.apply()
  }
}
