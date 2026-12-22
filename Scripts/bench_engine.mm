#import <Foundation/Foundation.h>
#import "../Ghostwriter/InferenceService/GWEngine.h"
#include <mach/mach.h>
#include <chrono>
#include <cmath>
#include <vector>
#include <algorithm>

static NSUInteger graphemes(NSString *s) {
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < s.length; ++count)
        i = NSMaxRange([s rangeOfComposedCharacterSequenceAtIndex:i]);
    return count;
}

static double currentMemoryMB() {
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count) == KERN_SUCCESS) {
        return static_cast<double>(vmInfo.phys_footprint) / (1024.0 * 1024.0);
    }
    return 0.0;
}

static NSString *sanitizeFirstWordCheck(NSString *raw, NSString *prefix) {
    if (!raw || raw.length == 0) return nil;
    NSString *s = raw;
    NSRange nl = [s rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]];
    if (nl.location != NSNotFound) {
        s = [s substringToIndex:nl.location];
    }
    while (s.length > 0 && [s hasSuffix:@" "]) {
        s = [s substringToIndex:s.length - 1];
    }
    if (prefix.length > 0 && [prefix hasSuffix:@" "] && [s hasPrefix:@" "]) {
        s = [s substringFromIndex:1];
    }
    if (s.length == 0) return nil;
    NSRange wordRange = [s rangeOfCharacterFromSet:[NSCharacterSet alphanumericCharacterSet]];
    if (wordRange.location == NSNotFound) return nil;
    return s;
}

static NSString *firstWordOf(NSString *text) {
    if (!text || text.length == 0) return nil;
    NSUInteger len = text.length;
    NSUInteger i = 0;
    NSCharacterSet *wordChars = [NSCharacterSet alphanumericCharacterSet];
    while (i < len && ![wordChars characterIsMember:[text characterAtIndex:i]]) {
        i++;
    }
    if (i >= len) return nil;
    while (i < len) {
        unichar c = [text characterAtIndex:i];
        if ([wordChars characterIsMember:c]) {
            i++;
        } else if ((c == '\'' || c == '-' || c == 0x2019) && i + 1 < len && [wordChars characterIsMember:[text characterAtIndex:i + 1]]) {
            i += 2;
        } else {
            break;
        }
    }
    return [text substringToIndex:i];
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        if (argc < 7) {
            fprintf(stderr, "Usage: bench_engine <model_id> <model_path> <jsonl_path> <split:tune|heldout> <out_csv> <out_latency_csv>\n");
            return 1;
        }
        NSString *modelID = [NSString stringWithUTF8String:argv[1]];
        NSString *modelPath = [NSString stringWithUTF8String:argv[2]];
        NSString *jsonlPath = [NSString stringWithUTF8String:argv[3]];
        NSString *targetSplit = [NSString stringWithUTF8String:argv[4]];
        NSString *outCSV = [NSString stringWithUTF8String:argv[5]];
        NSString *outLatCSV = [NSString stringWithUTF8String:argv[6]];

        NSError *err = nil;
        NSString *content = [NSString stringWithContentsOfFile:jsonlPath encoding:NSUTF8StringEncoding error:&err];
        if (!content) {
            fprintf(stderr, "Failed to read fixtures: %s\n", err.localizedDescription.UTF8String);
            return 1;
        }

        NSMutableArray<NSDictionary *> *cases = [NSMutableArray array];
        for (NSString *line in [content componentsSeparatedByString:@"\n"]) {
            if (line.length == 0) continue;
            NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"split"] isEqualToString:targetSplit]) {
                [cases addObject:obj];
            }
        }

        GWEngine *engine = [[GWEngine alloc] init];
        auto loadStart = std::chrono::steady_clock::now();
        BOOL ok = [engine loadModelAtPath:modelPath error:&err];
        auto loadEnd = std::chrono::steady_clock::now();
        double coldLoadMs = std::chrono::duration<double, std::milli>(loadEnd - loadStart).count();
        if (!ok) {
            fprintf(stderr, "Failed to load model %s: %s\n", modelPath.UTF8String, err.localizedDescription.UTF8String);
            return 2;
        }

        // GW_BACKGROUND names a text file to place before every draft. GW_TIMEOUT_MS replaces the 500 ms limit.
        const char *backgroundPath = getenv("GW_BACKGROUND");
        if (backgroundPath) engine.background = [NSString stringWithContentsOfFile:@(backgroundPath) encoding:NSUTF8StringEncoding error:nil] ?: @"";
        NSString *baseBackground = engine.background;
        const char *templatePath = getenv("GW_CONTEXT");
        NSString *contextTemplate = templatePath ? [NSString stringWithContentsOfFile:@(templatePath) encoding:NSUTF8StringEncoding error:nil] : nil;
        const char *timeoutText = getenv("GW_TIMEOUT_MS");
        const NSInteger timeoutMs = timeoutText ? atoi(timeoutText) : 500;

        double peakMemMB = currentMemoryMB();

        // Sweep confidence thresholds (0.0, 0.25, 0.5) on the same greedy trajectories
        // by running the real embedded GWEngine per edit!
        double thresholds[] = {0.0, 0.25, 0.5};
        int numThresholds = [targetSplit isEqualToString:@"tune"] ? 3 : 1;
        if ([targetSplit isEqualToString:@"heldout"]) {
            thresholds[0] = (argc >= 8) ? atof(argv[7]) : 0.25;
        }

        NSMutableString *csv = [NSMutableString stringWithString:@"case_id,engine,split,pace,warm,offered,first_ms,manual_keys,actual_keys,accepts,repairs,exact,wrong_field,duplicate,secure_read,stolen_idle\n"];
        NSMutableString *latCsv = [NSMutableString stringWithString:@"case_id,engine,split,threshold,edit_idx,first_word_ms,confidence,offered,correct\n"];

        int64_t reqID = 1;

        for (int tIdx = 0; tIdx < numThresholds; ++tIdx) {
            double confThreshold = thresholds[tIdx];
            int totalManual = 0;
            int totalActual = 0;
            int totalAccepts = 0;
            int totalOffers = 0;
            int totalEdits = 0;
            std::vector<double> firstWordLatencies;

            for (NSDictionary *item in cases) {
                NSString *cid = item[@"id"];
                NSString *prefix = item[@"prefix"];
                NSString *target = item[@"target"];
                NSString *current = prefix;
                NSUInteger manualKeys = graphemes([target substringFromIndex:prefix.length]);
                NSUInteger actualKeys = 0;
                int caseAccepts = 0;
                int caseOffered = 0;
                double caseFirstMs = -1.0;

                // A case may bring the text above the draft. GW_CONTEXT is a template with {background} and {context}.
                if (contextTemplate && item[@"context"]) {
                    engine.background = [[contextTemplate stringByReplacingOccurrencesOfString:@"{background}" withString:baseBackground]
                        stringByReplacingOccurrencesOfString:@"{context}" withString:item[@"context"]];
                }
                [engine resetContext];
                int editIdx = 0;

                while (current.length < target.length) {
                    NSString *remaining = [target substringFromIndex:current.length];
                    totalEdits++;
                    editIdx++;

                    __block double firstFrameMs = -1.0;
                    __block NSString *bestVisible = nil;
                    __block double bestConf = 0.0;

                    auto t0 = std::chrono::steady_clock::now();
                    [engine generateForPrefix:current
                                    requestID:reqID++
                                    maxTokens:24
                                     maxWords:7
                                    timeoutMs:timeoutMs
                                      onFrame:^(NSInteger sequence, NSString *suffix, double confidence, BOOL isFinal) {
                        (void)sequence;
                        (void)isFinal;
                        NSString *san = sanitizeFirstWordCheck(suffix, current);
                        if (san && firstFrameMs < 0.0) {
                            auto t1 = std::chrono::steady_clock::now();
                            firstFrameMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
                        }
                        if (san) {
                            bestVisible = san;
                            bestConf = confidence;
                        }
                    }];

                    BOOL offered = (bestVisible != nil && bestConf >= confThreshold);
                    if (tIdx == 0 || [targetSplit isEqualToString:@"heldout"]) {
                        [latCsv appendFormat:@"%@,%@,%@,%.2f,%d,%.2f,%.4f,%d,%d\n",
                         cid, modelID, targetSplit, confThreshold, editIdx,
                         (firstFrameMs >= 0 ? firstFrameMs : -1.0), bestConf, offered ? 1 : 0,
                         [remaining hasPrefix:firstWordOf(bestVisible) ?: @"\x01"] ? 1 : 0];
                    }

                    if (offered) {
                        caseOffered++;
                        totalOffers++;
                        if (firstFrameMs >= 0.0) {
                            firstWordLatencies.push_back(firstFrameMs);
                            if (caseFirstMs < 0.0) caseFirstMs = firstFrameMs;
                        }

                        // Page 21 deterministic replay acceptance rule:
                        if ([remaining hasPrefix:bestVisible] && graphemes(bestVisible) > 1) {
                            current = [current stringByAppendingString:bestVisible];
                            actualKeys += 1;
                            caseAccepts += 1;
                            totalAccepts += 1;
                            continue;
                        }
                        NSString *fw = firstWordOf(bestVisible);
                        if (fw && [remaining hasPrefix:fw] && graphemes(fw) > 1) {
                            current = [current stringByAppendingString:fw];
                            actualKeys += 1;
                            caseAccepts += 1;
                            totalAccepts += 1;
                            continue;
                        }
                    }

                    // Otherwise type next character.
                    NSRange firstCharRange = [remaining rangeOfComposedCharacterSequenceAtIndex:0];
                    NSString *nextChar = [remaining substringWithRange:firstCharRange];
                    current = [current stringByAppendingString:nextChar];
                    actualKeys += 1;
                }

                peakMemMB = std::max(peakMemMB, currentMemoryMB());
                totalManual += static_cast<int>(manualKeys);
                totalActual += static_cast<int>(actualKeys);

                if (tIdx == 0 || [targetSplit isEqualToString:@"heldout"]) {
                    NSString *firstMsStr = (caseFirstMs >= 0.0) ? [NSString stringWithFormat:@"%.2f", caseFirstMs] : @"";
                    [csv appendFormat:@"%@,%@,%@,,1,%d,%@,%lu,%lu,%d,,%d,,,,\n",
                     cid, modelID, targetSplit, caseOffered, firstMsStr,
                     (unsigned long)manualKeys, (unsigned long)actualKeys, caseAccepts,
                     [current isEqualToString:target] ? 1 : 0];
                }
            }

            std::sort(firstWordLatencies.begin(), firstWordLatencies.end());
            auto pct = [&](double p) -> double {
                if (firstWordLatencies.empty()) return 0.0;
                size_t rank = static_cast<size_t>(std::ceil((p / 100.0) * static_cast<double>(firstWordLatencies.size())));
                size_t idx = std::min(firstWordLatencies.size() - 1, rank > 0 ? rank - 1 : 0);
                return firstWordLatencies[idx];
            };

            int saved = totalManual - totalActual;
            double savedPct = totalManual > 0 ? (100.0 * static_cast<double>(saved) / static_cast<double>(totalManual)) : 0.0;
            double coveragePct = totalEdits > 0 ? (100.0 * static_cast<double>(totalOffers) / static_cast<double>(totalEdits)) : 0.0;
            printf("SUMMARY model=%s split=%s conf=%.2f cold_load_ms=%.1f peak_mem_mb=%.1f cases=%lu edits=%d offers=%d coverage_pct=%.1f inf_med_ms=%.2f inf_p95_ms=%.2f manual_keys=%d actual_keys=%d saved_keys=%d saved_pct=%.2f accepts=%d\n",
                   modelID.UTF8String, targetSplit.UTF8String, confThreshold, coldLoadMs, peakMemMB,
                   (unsigned long)cases.count, totalEdits, totalOffers, coveragePct,
                   pct(50.0), pct(95.0), totalManual, totalActual, saved, savedPct, totalAccepts);
            fflush(stdout);
        }

        [csv writeToFile:outCSV atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [latCsv writeToFile:outLatCSV atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [engine unloadModel];
    }
    return 0;
}
