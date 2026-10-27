package com.fentanest.mysafetyreport

import android.content.Context

/** Production is identity. An alternate build entry may supply isolated storage. */
object StorageContextHooks {
    @Volatile var wrap: (Context) -> Context = { it }
}
