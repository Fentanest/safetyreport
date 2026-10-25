package com.fentanest.mysafetyreport

import java.io.File

fun main() {
    val files = listOf("a.db", "a.db-wal", "a.db-shm", "x.json", "folder/x.json").map { File("/fixture/$it") }
    val names = planFileExportNames(files, setOf("a.db", "a (1).db-shm", "x.json"))
    check(names[files[0]] == "a (2).db")
    check(names[files[1]] == "a (2).db-wal")
    check(names[files[2]] == "a (2).db-shm")
    check(names[files[3]] == "x (1).json")
    check(names[files[4]] == "x (2).json")
    check(names.values.toSet().size == files.size)
    val unchanged = planFileExportNames(files.take(3), emptySet())
    check(unchanged.values.toList() == listOf("a.db", "a.db-wal", "a.db-shm"))
    println("PASS: SAF name collisions, duplicate basenames, paired DB sidecars")
}
