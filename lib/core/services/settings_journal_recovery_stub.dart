Future<void> recoverSettingsJournal(String directory,
    {int compactAboveBytes = 32 * 1024 * 1024,
    int minReclaimableBytes = 8 * 1024 * 1024,
    bool allowRoutineCompaction = true}) async {}
