  // Starts reporting. Runs last, after every part has set up its state.

  setInterval(() => {
    reportBilibiliPlayInfo();
    report(false);
  }, 180);
  reportBilibiliPlayInfo();
  report(true);
