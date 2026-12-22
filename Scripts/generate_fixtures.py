import json, pathlib

# 120 synthetic positive evaluation cases per PLAN.md page 8:
# - 40 natural messages (27 tune, 13 heldout)
# - 30 AI prompts (20 tune, 10 heldout)
# - 20 edits after dictation (13 tune, 7 heldout)
# - 15 partial names or contractions (10 tune, 5 heldout)
# - 15 Bengali, transliterated, or mixed-language cases (10 tune, 5 heldout)
# Total: 80 tune, 40 heldout, grouped cleanly so related phrases stay in the same split.

natural_messages = [
    ("m01", "msg_draft", "tune", "I will sen", "I will send the draft tomorrow."),
    ("m02", "msg_draft", "tune", "Please let me know if you", "Please let me know if you need anything else."),
    ("m03", "msg_meet", "tune", "Can we meet tomo", "Can we meet tomorrow morning at ten?"),
    ("m04", "msg_meet", "tune", "Thanks for the quick upda", "Thanks for the quick update on this."),
    ("m05", "msg_review", "tune", "I just finished review", "I just finished reviewing the pull request."),
    ("m06", "msg_review", "tune", "Let me take a quick lo", "Let me take a quick look at the logs."),
    ("m07", "msg_sched", "tune", "Sorry for the late rep", "Sorry for the late reply, I was in meetings."),
    ("m08", "msg_sched", "tune", "Does Friday afternoon wo", "Does Friday afternoon work for you?"),
    ("m09", "msg_call", "tune", "I am running five min", "I am running five minutes late for the call."),
    ("m10", "msg_call", "tune", "Could you share the li", "Could you share the link to the document?"),
    ("m11", "msg_ack", "tune", "Sounds good, I will ta", "Sounds good, I will take care of it today."),
    ("m12", "msg_ack", "tune", "Let me double check th", "Let me double check the numbers before sending."),
    ("m13", "msg_help", "tune", "Happy to jump on a qu", "Happy to jump on a quick call if helpful."),
    ("m14", "msg_help", "tune", "Just following up on m", "Just following up on my earlier message."),
    ("m15", "msg_team", "tune", "We should probably wait un", "We should probably wait until next week."),
    ("m16", "msg_team", "tune", "I have attached the lat", "I have attached the latest version for review."),
    ("m17", "msg_plan", "tune", "Let us align on the ne", "Let us align on the next steps tomorrow."),
    ("m18", "msg_plan", "tune", "That makes complete sen", "That makes complete sense to me."),
    ("m19", "msg_fix", "tune", "I think we found the ro", "I think we found the root cause of the issue."),
    ("m20", "msg_fix", "tune", "Can you verify whether th", "Can you verify whether this works on your side?"),
    ("m21", "msg_note", "tune", "No rush at all, whene", "No rush at all, whenever you have a moment."),
    ("m22", "msg_note", "tune", "Appreciate your help wi", "Appreciate your help with this yesterday."),
    ("m23", "msg_doc", "tune", "I will update the docu", "I will update the documentation this afternoon."),
    ("m24", "msg_doc", "tune", "Let me know once you ha", "Let me know once you have had a chance to read it."),
    ("m25", "msg_ship", "tune", "Everything looks ready to", "Everything looks ready to go for the release."),
    ("m26", "msg_ship", "tune", "We can revisit this aft", "We can revisit this after the launch."),
    ("m27", "msg_bye", "tune", "Have a great weekend an", "Have a great weekend and talk on Monday."),
    # Held-out natural messages (13)
    ("m28", "msg_ho_1", "heldout", "I will get back to yo", "I will get back to you by end of day."),
    ("m29", "msg_ho_2", "heldout", "Could you please confirm th", "Could you please confirm the final schedule?"),
    ("m30", "msg_ho_3", "heldout", "Thank you so much for yo", "Thank you so much for your patience."),
    ("m31", "msg_ho_4", "heldout", "Let me know what you th", "Let me know what you think about this approach."),
    ("m32", "msg_ho_5", "heldout", "I am wrapping up the fi", "I am wrapping up the final edits right now."),
    ("m33", "msg_ho_6", "heldout", "Please feel free to rea", "Please feel free to reach out anytime."),
    ("m34", "msg_ho_7", "heldout", "Just wanted to give you a", "Just wanted to give you a quick heads up."),
    ("m35", "msg_ho_8", "heldout", "We noticed a small iss", "We noticed a small issue during testing."),
    ("m36", "msg_ho_9", "heldout", "Can we push the meeting ba", "Can we push the meeting back by thirty minutes?"),
    ("m37", "msg_ho_10", "heldout", "Looking forward to hearing fr", "Looking forward to hearing from you soon."),
    ("m38", "msg_ho_11", "heldout", "I will send over the no", "I will send over the notes right after."),
    ("m39", "msg_ho_12", "heldout", "That sounds like a solid", "That sounds like a solid plan to me."),
    ("m40", "msg_ho_13", "heldout", "Let us catch up early ne", "Let us catch up early next week."),
]

ai_prompts = [
    ("a01", "ai_sum", "tune", "Summarize the key takea", "Summarize the key takeaways from this article."),
    ("a02", "ai_sum", "tune", "Explain the difference betw", "Explain the difference between these two approaches."),
    ("a03", "ai_code", "tune", "Write a short Python scr", "Write a short Python script to parse the CSV file."),
    ("a04", "ai_code", "tune", "Refactor this function to", "Refactor this function to reduce duplication."),
    ("a05", "ai_edit", "tune", "Rewrite the paragraph bel", "Rewrite the paragraph below to be more concise."),
    ("a06", "ai_edit", "tune", "Make this email sound mo", "Make this email sound more polite and direct."),
    ("a07", "ai_test", "tune", "Generate unit tests cover", "Generate unit tests covering the edge cases."),
    ("a08", "ai_test", "tune", "What are the main trade", "What are the main trade-offs of this design?"),
    ("a09", "ai_sql", "tune", "Optimize this SQL query fo", "Optimize this SQL query for large tables."),
    ("a10", "ai_dbg", "tune", "Help me debug why this", "Help me debug why this request times out."),
    ("a11", "ai_cmp", "tune", "Compare the performance of", "Compare the performance of both options."),
    ("a12", "ai_lst", "tune", "Give me a bulleted list", "Give me a bulleted list of the main risks."),
    ("a13", "ai_arch", "tune", "Propose a simple architec", "Propose a simple architecture for local caching."),
    ("a14", "ai_rev", "tune", "Review this code for po", "Review this code for potential memory leaks."),
    ("a15", "ai_doc", "tune", "Draft a short release no", "Draft a short release note for this change."),
    ("a16", "ai_err", "tune", "Why does Swift 6 reject", "Why does Swift 6 reject this actor capture?"),
    ("a17", "ai_cmd", "tune", "Show me the terminal comm", "Show me the terminal command to inspect symbols."),
    ("a18", "ai_chk", "tune", "Check whether there are an", "Check whether there are any missing edge cases."),
    ("a19", "ai_step", "tune", "Walk me through the steps", "Walk me through the steps to reproduce this."),
    ("a20", "ai_out", "tune", "Return the result as va", "Return the result as valid JSON only."),
    # Held-out AI prompts (10)
    ("a21", "ai_ho_1", "heldout", "Convert this markdown tab", "Convert this markdown table into CSV format."),
    ("a22", "ai_ho_2", "heldout", "Suggest three cleaner nam", "Suggest three cleaner names for this module."),
    ("a23", "ai_ho_3", "heldout", "Identify any race conditi", "Identify any race conditions in this handler."),
    ("a24", "ai_ho_4", "heldout", "Turn these rough notes in", "Turn these rough notes into a clear checklist."),
    ("a25", "ai_ho_5", "heldout", "Explain this error messag", "Explain this error message in plain English."),
    ("a26", "ai_ho_6", "heldout", "Keep the same meaning bu", "Keep the same meaning but shorten by half."),
    ("a27", "ai_ho_7", "heldout", "List the assumptions behi", "List the assumptions behind this benchmark."),
    ("a28", "ai_ho_8", "heldout", "How can I measure laten", "How can I measure latency accurately on macOS?"),
    ("a29", "ai_ho_9", "heldout", "Write a concise commit me", "Write a concise commit message for this diff."),
    ("a30", "ai_ho_10", "heldout", "Point out any security ri", "Point out any security risks in this flow."),
]

dictation_edits = [
    ("d01", "dic_1", "tune", "We talked about the roadmap earlier, and now I want to add one more det", "We talked about the roadmap earlier, and now I want to add one more detail."),
    ("d02", "dic_2", "tune", "The meeting went well overall, though we still need to finalize the bud", "The meeting went well overall, though we still need to finalize the budget."),
    ("d03", "dic_3", "tune", "I dictated the first draft on my walk and just wanted to tighten the con", "I dictated the first draft on my walk and just wanted to tighten the conclusion."),
    ("d04", "dic_4", "tune", "Please ignore the earlier attachment because I forgot to include the sum", "Please ignore the earlier attachment because I forgot to include the summary."),
    ("d05", "dic_5", "tune", "After looking at the benchmark numbers, I think we should pick the sma", "After looking at the benchmark numbers, I think we should pick the smaller model."),
    ("d06", "dic_6", "tune", "The build succeeded locally, so the next step is to run the regression", "The build succeeded locally, so the next step is to run the regression suite."),
    ("d07", "dic_7", "tune", "I paused dictation for a second just to fix the spelling of that", "I paused dictation for a second just to fix the spelling of that name."),
    ("d08", "dic_8", "tune", "If the battery impact stays low, we can keep it running in the back", "If the battery impact stays low, we can keep it running in the background."),
    ("d09", "dic_9", "tune", "Everything is stored locally on disk, so nothing ever leaves the mac", "Everything is stored locally on disk, so nothing ever leaves the machine."),
    ("d10", "dic_10", "tune", "We should keep the fallback path simple in case an app changes its", "We should keep the fallback path simple in case an app changes its layout."),
    ("d11", "dic_11", "tune", "Before we merge the branch, let us double check the signing and ver", "Before we merge the branch, let us double check the signing and verification."),
    ("d12", "dic_12", "tune", "Let me add a quick note at the bottom so nobody misses the dead", "Let me add a quick note at the bottom so nobody misses the deadline."),
    ("d13", "dic_13", "tune", "Once the tests are green, I will package the release and install it", "Once the tests are green, I will package the release and install it locally."),
    # Held-out dictation edits (7)
    ("d14", "dic_ho_1", "heldout", "I finished speaking the outline and now I am adding the exact num", "I finished speaking the outline and now I am adding the exact numbers."),
    ("d15", "dic_ho_2", "heldout", "Thanks for catching that typo, I just updated the second parag", "Thanks for catching that typo, I just updated the second paragraph."),
    ("d16", "dic_ho_3", "heldout", "If anything breaks during the trial, we can roll back in less than a", "If anything breaks during the trial, we can roll back in less than a minute."),
    ("d17", "dic_ho_4", "heldout", "The audio transcript missed the last phrase, so I will type the res", "The audio transcript missed the last phrase, so I will type the rest."),
    ("d18", "dic_ho_5", "heldout", "Let us make sure the overlay disappears immediately whenever focus cha", "Let us make sure the overlay disappears immediately whenever focus changes."),
    ("d19", "dic_ho_6", "heldout", "We tested both models on the same prompts and compared their median lat", "We tested both models on the same prompts and compared their median latency."),
    ("d20", "dic_ho_7", "heldout", "After switching back to the editor, press Tab once to accept the next", "After switching back to the editor, press Tab once to accept the next word."),
]

contractions_names = [
    ("c01", "con_1", "tune", "I don'", "I don't think we need to change that."),
    ("c02", "con_2", "tune", "It won'", "It won't take more than five minutes."),
    ("c03", "con_3", "tune", "We shouldn'", "We shouldn't ship this without tests."),
    ("c04", "con_4", "tune", "That's a well-", "That's a well-known limitation on macOS."),
    ("c05", "con_5", "tune", "Let's keep it up-", "Let's keep it up-to-date every week."),
    ("c06", "con_6", "tune", "You'll probably want to", "You'll probably want to restart the app."),
    ("c07", "con_7", "tune", "They're already working on", "They're already working on the fix."),
    ("c08", "con_8", "tune", "It's been a long-", "It's been a long-running discussion."),
    ("c09", "con_9", "tune", "I've been meaning to", "I've been meaning to follow up on this."),
    ("c10", "con_10", "tune", "We can't reproduce it", "We can't reproduce it in Debug mode."),
    # Held-out (5)
    ("c11", "con_ho_1", "heldout", "Isn't it better to", "Isn't it better to keep it local?"),
    ("c12", "con_ho_2", "heldout", "We'd love to hear", "We'd love to hear your feedback."),
    ("c13", "con_ho_3", "heldout", "Use a non-", "Use a non-activating panel for previews."),
    ("c14", "con_ho_4", "heldout", "They haven't replied to", "They haven't replied to the thread yet."),
    ("c15", "con_ho_5", "heldout", "He'll send the real-", "He'll send the real-time report soon."),
]

bengali_mixed = [
    ("b01", "bn_1", "tune", "Ami ajke bike", "Ami ajke bikele dekha korbo."),
    ("b02", "bn_2", "tune", "Tumi ki kal sok", "Tumi ki kal sokale free acho?"),
    ("b03", "bn_3", "tune", "Eta khub sund", "Eta khub sundor hoyeche."),
    ("b04", "bn_4", "tune", "Amra next week e", "Amra next week e meeting ta korbo."),
    ("b05", "bn_5", "tune", "Please message ta check", "Please message ta check kore janio."),
    ("b06", "bn_6", "tune", "আমি আজকে বিকে", "আমি আজকে বিকেলে দেখা করব।"),
    ("b07", "bn_7", "tune", "তুমি কি কাল সকা", "তুমি কি কাল সকালে ফ্রি আছো?"),
    ("b08", "bn_8", "tune", "এই কাজটা শেষ ক", "এই কাজটা শেষ করে জানাবো।"),
    ("b09", "bn_9", "tune", "Kal rate update ta", "Kal rate update ta pathiye debo."),
    ("b10", "bn_10", "tune", "Aro kichu lagle bol", "Aro kichu lagle bolo amake."),
    # Held-out (5)
    ("b11", "bn_ho_1", "heldout", "Ami ekhon ektu byas", "Ami ekhon ektu byasto achi."),
    ("b12", "bn_ho_2", "heldout", "Pore abar kotha", "Pore abar kotha hobe."),
    ("b13", "bn_ho_3", "heldout", "আমরা কাল দুপুরে এক", "আমরা কাল দুপুরে একসাথে খাব।"),
    ("b14", "bn_ho_4", "heldout", "Draft ta ready hoye", "Draft ta ready hoye geche."),
    ("b15", "bn_ho_5", "heldout", "Thik ache, ami che", "Thik ache, ami check korchi."),
]

all_sets = [
    ("natural_messages", natural_messages),
    ("ai_prompts", ai_prompts),
    ("dictation_edits", dictation_edits),
    ("contractions_names", contractions_names),
    ("bengali_mixed", bengali_mixed),
]

out_path = pathlib.Path("Fixtures/eval_120.jsonl")
rows = []
tune_count = 0
heldout_count = 0
for cat, items in all_sets:
    for cid, grp, split, prefix, target in items:
        assert target.startswith(prefix) and len(target) > len(prefix), cid
        rows.append(dict(id=cid, group=grp, split=split, category=cat, prefix=prefix, target=target))
        if split == "tune":
            tune_count += 1
        else:
            heldout_count += 1

assert len(rows) == 120, len(rows)
assert tune_count == 80, tune_count
assert heldout_count == 40, heldout_count

out_path.write_text("\n".join(json.dumps(r, ensure_ascii=False) for r in rows) + "\n", encoding="utf-8")
print(f"Wrote {len(rows)} cases ({tune_count} tune, {heldout_count} heldout) to {out_path}")
