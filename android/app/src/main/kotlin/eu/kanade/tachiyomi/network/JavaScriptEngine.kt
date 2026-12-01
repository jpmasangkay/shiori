package eu.kanade.tachiyomi.network

import android.content.Context
import app.cash.quickjs.QuickJs
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Util for evaluating JavaScript in Tachiyomi / Keiyoushi extensions.
 */
@Suppress("Unused")
class JavaScriptEngine(@Suppress("UNUSED_PARAMETER") context: Context) {

    @Suppress("UNCHECKED_CAST")
    suspend fun <T> evaluate(script: String): T = withContext(Dispatchers.Default) {
        QuickJs.create().use { quickJs ->
            quickJs.evaluate(script) as T
        }
    }
}
