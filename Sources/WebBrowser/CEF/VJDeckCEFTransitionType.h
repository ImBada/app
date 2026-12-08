#pragma once

#import <Foundation/Foundation.h>

/// The parts of CEF's `cef_transition_type_t` (include/internal/cef_types.h) that Web Browser
/// history reads. Swift and the test bundle do not see CEF's headers, so the values are repeated
/// here; VJDeckCEFTabController.mm checks them against CEF's at compile time.

/// The source value sits in the low byte (`TT_SOURCE_MASK`).
static const uint32_t VJDeckCEFTransitionSourceMask = 0xFF;
static const uint32_t VJDeckCEFTransitionLink = 0;              // TT_LINK
static const uint32_t VJDeckCEFTransitionExplicit = 1;          // TT_EXPLICIT (LoadURL, CreateBrowser)
static const uint32_t VJDeckCEFTransitionAutoBookmark = 2;      // TT_AUTO_BOOKMARK
static const uint32_t VJDeckCEFTransitionGenerated = 5;         // TT_GENERATED
static const uint32_t VJDeckCEFTransitionAutoToplevel = 6;      // TT_AUTO_TOPLEVEL
static const uint32_t VJDeckCEFTransitionFormSubmit = 7;        // TT_FORM_SUBMIT
static const uint32_t VJDeckCEFTransitionReload = 8;            // TT_RELOAD
static const uint32_t VJDeckCEFTransitionKeyword = 9;           // TT_KEYWORD
static const uint32_t VJDeckCEFTransitionKeywordGenerated = 10; // TT_KEYWORD_GENERATED

/// Qualifier flags, ORed onto the source value.
static const uint32_t VJDeckCEFTransitionForwardBackFlag = 0x01000000;    // TT_FORWARD_BACK_FLAG
static const uint32_t VJDeckCEFTransitionDirectLoadFlag = 0x02000000;     // TT_DIRECT_LOAD_FLAG
static const uint32_t VJDeckCEFTransitionClientRedirectFlag = 0x40000000; // TT_CLIENT_REDIRECT_FLAG
static const uint32_t VJDeckCEFTransitionServerRedirectFlag = 0x80000000; // TT_SERVER_REDIRECT_FLAG

/// The transition to report for a same-document address change, from the committed navigation
/// entry. Chromium ORs `TT_FORWARD_BACK_FLAG` onto an entry it returns to and keeps it there, and a
/// `replaceState` reuses the current entry, so the flag alone would call a `replaceState` after Back
/// a history move. It counts only when the current entry index changed.
static inline uint32_t VJDeckCEFSameDocumentTransition(uint32_t entryTransition, int entryIndex, int previousIndex) {
    if (entryIndex == previousIndex) return entryTransition & ~VJDeckCEFTransitionForwardBackFlag;
    return entryTransition;
}
