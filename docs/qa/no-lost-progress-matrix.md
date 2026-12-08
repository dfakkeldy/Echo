# No lost progress QA matrix

This is the C-13a acceptance spec for Slice 1. Cite the row IDs in each fix
PR. C-13b records the build, platform, test or device run, expected outcome,
actual outcome, and pass or fail for each row.

For playback, measure loss in media seconds from the last durable position to
the position just before the event. Compare positions in the same book and
track order. An explicit seek or a deliberate restart at zero establishes a
new position. Test every supported speed with writable storage. C-2 triggers
a checkpoint after 15 seconds of wall time or media time, whichever comes
first, after a seek over 5 seconds, and on chapter change. If three consecutive
writes fail, expect a visible error. Record that outcome separately from a
pass against the playback bound.

| ID | Case | Maximum loss | Expected evidence | Plan items |
| --- | --- | --- | --- | --- |
| P1 | Phone call interrupts playback | 20 media seconds | Compare the position before interruption with the resumed position. Exercise both resuming in place and relaunching after interruption. | C-2 |
| P2 | Audio route changes during playback | 20 media seconds | Disconnect the active audio route. Compare the position before the change with the recovered position in the same book. | C-2 |
| P3 | iOS terminates during playback or a checkpoint write | 20 media seconds | Exercise all speed presets and a chapter boundary. Inject a delayed or interrupted write and verify that the last complete checkpoint survives. Verify simulator termination and record device eviction separately. | C-2 |
| P4 | Audiobook container path changes | 20 media seconds | Restore from a manifest with an old container UUID and multiple tracks. Verify the same relative track and saved offset. Verify that a failed restore cannot overwrite trusted server progress. | C-4a, C-4b |
| P5 | ABS is offline during playback, pause or backgrounding | 20 media seconds locally. After reconnect, the server reaches the latest eligible local checkpoint unless newer server progress wins reconciliation. | Relaunch with pending progress. Exercise two books, two servers, an uncertain response and retry. Check that a stale response or incomplete restore cannot corrupt either book. | C-2, C-4a, C-3a, C-3b |
| P6 | Watch is unreachable during a phone seek or a long chapter | 20 media seconds of recovered playback. Phone publication age is at most 5 wall seconds during steady playback. | Test a 20-minute and a 3-hour chapter. Check phone-generated Watch and App Group positions. Seek while disconnected and verify convergence once the Watch receives the updated state. Check immediate publication on seek, chapter change and pause. Disconnected transport has no delivery-time bound. | B-7.3 |
| P7 | Mac quits during playback or a pending write | 20 media seconds | Quit and reopen with a write in flight. Check the recovered position and that pending ABS work can retry. Inject a database open failure and check that Echo reports it. | C-2, C-3b, C-10.10, C-10.11 |
| C1 | Watch voice memo arrives while the receiver callback returns | 0 lost captures | Deliver the file and remove the temporary source as the callback returns. Verify that the saved capture can still be opened. | C-9(1) |
| C2 | Watch is unreachable during capture or loses the receipt | 0 lost captures | Capture offline, relaunch and reconnect. Check that retry creates one durable record and that a receipt clears the queued copy. | C-9(3), C-5a |
| C3 | Call, route change, termination or Mac quit interrupts capture | 0 lost captures confirmed saved or queued | Interrupt at each write stage. Check that confirmed captures survive and that an interrupted write cannot produce a success cue. Check that a Mac database open failure cannot report a capture as saved. | C-5a, C-9(3), C-10.10, C-10.11 |

Run the C-2 unit tests before Slice 2 adds the ResumeCheckpoint signpost and
commit-budget measurements. C-13b also needs the capture persistence and
receipt work from Slice 3. Keep the ROADMAP no-lost-progress item open until
every row passes.
