  // Starts reporting. Runs last, after every part has set up its state.

  setInterval(() => {
    reportBilibiliPlayInfo();
    // See SOURCE_LOSS_RESCAN_MS. The report sets the request again while the loss is recent.
    if (rescanAfterSourceLoss) {
      rescanAfterSourceLoss = false;
      invalidateCandidateCache();
    }
    report(false);
  }, 180);
  reportBilibiliPlayInfo();
  report(true);
