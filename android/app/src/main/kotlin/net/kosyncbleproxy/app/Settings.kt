package net.kosyncbleproxy.app

import android.content.Context
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import net.kosyncbleproxy.core.Credentials

data class AppSettings(
    val serverUrl: String = "",
    val username: String = "",
    /** MD5 of the password; the plain password is never stored. */
    val key: String = "",
    val trustUserCas: Boolean = false,
    val startOnBoot: Boolean = false,
) {
    val credentials: Credentials?
        get() = if (username.isNotBlank() && key.isNotBlank()) Credentials(username, key) else null
}

private val Context.dataStore by preferencesDataStore("settings")

class SettingsRepo(private val context: Context) {
    private object K {
        val url = stringPreferencesKey("server_url")
        val user = stringPreferencesKey("username")
        val key = stringPreferencesKey("key")
        val trust = booleanPreferencesKey("trust_user_cas")
        val boot = booleanPreferencesKey("start_on_boot")
    }

    val flow: Flow<AppSettings> = context.dataStore.data.map { it.toSettings() }

    suspend fun current(): AppSettings = flow.first()

    suspend fun save(s: AppSettings) {
        context.dataStore.edit {
            it[K.url] = s.serverUrl.trim()
            it[K.user] = s.username.trim()
            it[K.key] = s.key
            it[K.trust] = s.trustUserCas
            it[K.boot] = s.startOnBoot
        }
    }

    private fun Preferences.toSettings() = AppSettings(
        serverUrl = this[K.url] ?: "",
        username = this[K.user] ?: "",
        key = this[K.key] ?: "",
        trustUserCas = this[K.trust] ?: false,
        startOnBoot = this[K.boot] ?: false,
    )
}
