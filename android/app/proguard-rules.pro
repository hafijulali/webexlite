# WorkManager's generated Room database and worker factory use reflection.
-keep class androidx.work.impl.WorkDatabase_Impl {
    public <init>();
}
-keep class dev.hafijul.webexlite.MessageAlertWork {
    public <init>(android.content.Context, androidx.work.WorkerParameters);
}
