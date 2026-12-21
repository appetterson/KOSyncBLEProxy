package net.kosyncbleproxy.app

import net.kosyncbleproxy.core.Credentials
import net.kosyncbleproxy.core.KosyncClient
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import java.security.KeyStore
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManagerFactory
import javax.net.ssl.X509TrustManager

object Http {
    /**
     * Each call is capped at 8 s so that a get_progress that also flushes
     * (three calls) stays inside the 30 s answer deadline of protocol.md §4.
     */
    fun client(trustUserCas: Boolean): OkHttpClient {
        val b = OkHttpClient.Builder()
            .connectTimeout(5, TimeUnit.SECONDS)
            .callTimeout(8, TimeUnit.SECONDS)
        if (!trustUserCas) {
            val tm = systemOnlyTrustManager()
            val ctx = SSLContext.getInstance("TLS").apply { init(null, arrayOf(tm), null) }
            b.sslSocketFactory(ctx.socketFactory, tm)
        }
        return b.build()
    }

    /** Null if [url] is not an http(s) URL. */
    fun kosync(url: String, credentials: Credentials?, trustUserCas: Boolean): KosyncClient? {
        val base = url.trim().toHttpUrlOrNull() ?: return null
        return KosyncClient(client(trustUserCas), base, credentials)
    }

    /** Trusts only the CAs shipped with the OS, not ones the user installed. */
    private fun systemOnlyTrustManager(): X509TrustManager {
        val android = KeyStore.getInstance("AndroidCAStore").apply { load(null) }
        val system = KeyStore.getInstance(KeyStore.getDefaultType()).apply { load(null) }
        for (alias in android.aliases()) {
            if (alias.startsWith("system:")) system.setCertificateEntry(alias, android.getCertificate(alias))
        }
        val tmf = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm()).apply { init(system) }
        return tmf.trustManagers.filterIsInstance<X509TrustManager>().first()
    }
}
