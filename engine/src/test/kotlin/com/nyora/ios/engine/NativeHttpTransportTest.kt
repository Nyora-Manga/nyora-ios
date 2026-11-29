package com.nyora.ios.engine

import kotlin.test.Test
import kotlin.test.assertEquals
import okhttp3.OkHttpClient
import okhttp3.Request

class NativeHttpTransportTest {
    @Test
    fun responseUsesUrlSessionsFinalRedirectUrl() {
        NativeHttpTransport.handler = NativeHttpTransport.Handler {
            NativeHttpResponse(
                status = 200,
                headers = emptyMap(),
                body = "ok".toByteArray(),
                finalUrl = "https://final.example/path/",
            )
        }
        try {
            val response = OkHttpClient.Builder()
                .addInterceptor(NativeTransportInterceptor)
                .build()
                .newCall(Request.Builder().url("https://original.example/start").build())
                .execute()

            response.use {
                assertEquals("https://final.example/path/", it.request.url.toString())
            }
        } finally {
            NativeHttpTransport.handler = null
        }
    }
}
