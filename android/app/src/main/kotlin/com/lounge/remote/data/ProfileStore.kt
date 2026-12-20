package com.lounge.remote.data

import android.content.Context
import android.content.SharedPreferences
import kotlinx.serialization.encodeToString

class ProfileStore(context: Context) {
  private val prefs: SharedPreferences =
    context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

  fun loadProfiles(): List<SavedMacProfile> {
    val raw = prefs.getString(KEY_PROFILES, null).orEmpty()
    if (raw.isEmpty()) return emptyList()
    return runCatching { LoungeJson.decodeFromString<List<SavedMacProfile>>(raw) }
      .getOrDefault(emptyList())
  }

  fun saveProfiles(profiles: List<SavedMacProfile>) {
    val encoded = LoungeJson.encodeToString(profiles)
    prefs.edit().putString(KEY_PROFILES, encoded).apply()
  }

  var activeProfileId: String
    get() = prefs.getString(KEY_ACTIVE_PROFILE_ID, "").orEmpty()
    set(value) = prefs.edit().putString(KEY_ACTIVE_PROFILE_ID, value).apply()

  var trackpadSensitivity: Float
    get() = prefs.getFloat(KEY_TRACKPAD_SENSITIVITY, 1.45f).coerceIn(0.6f, 3.0f)
    set(value) = prefs.edit().putFloat(KEY_TRACKPAD_SENSITIVITY, value.coerceIn(0.6f, 3.0f)).apply()

  var localCursorEnabled: Boolean
    get() = prefs.getBoolean(KEY_LOCAL_CURSOR, true)
    set(value) = prefs.edit().putBoolean(KEY_LOCAL_CURSOR, value).apply()

  var mouseDockMode: String
    get() = prefs.getString(KEY_MOUSE_DOCK_MODE, "trackpad") ?: "trackpad"
    set(value) = prefs.edit().putString(KEY_MOUSE_DOCK_MODE, value).apply()

  var virtualDisplayDefault: Boolean
    get() = prefs.getBoolean(KEY_VIRTUAL_DISPLAY_DEFAULT, false)
    set(value) = prefs.edit().putBoolean(KEY_VIRTUAL_DISPLAY_DEFAULT, value).apply()

  var preferredQuality: StreamQuality
    get() = StreamQuality.fromKey(prefs.getString(KEY_PREFERRED_QUALITY, StreamQuality.HD.key))
    set(value) = prefs.edit().putString(KEY_PREFERRED_QUALITY, value.key).apply()

  var defaultControlMode: ScreenControlMode
    get() = if (prefs.getString(KEY_CONTROL_MODE, "direct") == "trackpad") {
      ScreenControlMode.TRACKPAD
    } else {
      ScreenControlMode.DIRECT_TOUCH
    }
    set(value) = prefs.edit().putString(
      KEY_CONTROL_MODE,
      if (value == ScreenControlMode.TRACKPAD) "trackpad" else "direct",
    ).apply()

  companion object {
    private const val PREFS_NAME = "lounge_remote_prefs"
    private const val KEY_PROFILES = "profiles_v1"
    private const val KEY_ACTIVE_PROFILE_ID = "active_profile_id"
    private const val KEY_TRACKPAD_SENSITIVITY = "trackpad_sensitivity"
    private const val KEY_LOCAL_CURSOR = "local_cursor_enabled"
    private const val KEY_MOUSE_DOCK_MODE = "mouse_dock_mode"
    private const val KEY_VIRTUAL_DISPLAY_DEFAULT = "virtual_display_default"
    private const val KEY_PREFERRED_QUALITY = "preferred_quality"
    private const val KEY_CONTROL_MODE = "control_mode"
  }
}
