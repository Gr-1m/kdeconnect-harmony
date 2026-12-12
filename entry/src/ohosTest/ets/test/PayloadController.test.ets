// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//
// T9 —— PayloadController 不变量单测（TEST_COVERAGE_PLAN_20260926.md 的 P2 项；AtomCode 认定为本计划下一未落地项）。
//
// 覆盖本类头注释 4 条不变量中**可测的部分**：
//   ① payload 终态是队列推进的唯一依据（别加 sleep）—— 终态以 transferId 为键；非本批次终态不得动队列
//   ② payloadSize>0 ∧ payloadTransferId==0 不建条目
//   ③ sanitizeFileName 拒路径穿越 / 空名回落 / 长度约束
//   ④ 终态兜底 failInflightReceives：控制连接断开 ⇒ 进行中的接收立即落 failed
//   附：forgetSendQueue 只清本目标设备的队列；pumpSendQueue 在目标不在线时走清账
//
// ⚠️ 本文件依赖 `libkdeconnect_napi.so`（PayloadController 顶层 import native）⇒ **只能设备侧跑**，
//    不进宿主纯逻辑通道（tools/arkts-logic-test.ps1）。
// ⚠️ **已知覆盖缺口（如实记录）**：`onSendPayloadSettled` 的"批次完成 toast"分支需 `sendTotal > 0`，
//    而该分支会调用 `$r('app.string.toast_send_batch_done')`；为免在非 UI 测试上下文依赖 `$r()`
//    资源解析，本套件把该分支**以 sendTotal=0 绕开**（其余语义仍完整覆盖）。该分支留待真机/UI 侧验证。
import { describe, it, expect } from '@ohos/hypium';
import { NetEvent } from 'libkdeconnect_napi.so';
import { PayloadController } from '../../../main/ets/state/PayloadController';
import { PayloadTransfer, PayloadState, PayloadDirection } from '../../../main/ets/model/PayloadModels';

const DEV: string = 'aaaa1111111111111111111111111111';
const DEV2: string = 'bbbb2222222222222222222222222222';

class Rec {
  logs: string[] = [];
  toasts: string[] = [];
  connected: string[] = [];

  hasLog(needle: string): boolean {
    return this.logs.some((l: string) => l.includes(needle));
  }
}

function controller(rec: Rec): PayloadController {
  const c: PayloadController = new PayloadController();
  c.log = (m: string): void => {
    rec.logs.push(m);
  };
  c.toast = (m: string): void => {
    rec.toasts.push(m);
  };
  c.resText = (resId: number): string => 'stub';
  c.hostFilesDir = (): string => '/tmp/kdc';
  c.connectedDeviceIds = (): string[] => rec.connected;
  return c;
}

function transfer(tid: number, deviceId: string, direction: PayloadDirection, state: PayloadState): PayloadTransfer {
  // P0-A2 修复：`PayloadTransfer` 已由 interface 改为 `@Observed class`（MSG229 进度刷新重构）⇒
  // 必须经 `of()` 构造（对象字面量不再满足类型）。此问题此前一直让 ohosTest 编译不过（宿主通道不覆盖本套件）。
  const t: PayloadTransfer = PayloadTransfer.of({
    transferId: tid, deviceId: deviceId, direction: direction,
    state: state, fileName: `f${tid}.bin`, size: 100, bytesDone: 0, filePath: '', settled: false
  });
  return t;
}

function progressEvent(tid: number, size: number, bytesDone: number): NetEvent {
  const e: NetEvent = {
    type: 'payloadTransfer', deviceId: DEV, payloadTransferId: tid, payloadSize: size,
    payloadDirection: 'receive', payloadState: 'progress' as PayloadState, payloadBytesDone: bytesDone,
    payloadFileName: `f${tid}.bin`
  };
  return e;
}

function transferEvent(tid: number, size: number, state: PayloadState): NetEvent {
  const e: NetEvent = {
    type: 'payloadTransfer', deviceId: DEV, payloadTransferId: tid, payloadSize: size,
    payloadDirection: 'receive', payloadState: state, payloadFileName: `f${tid}.bin`
  };
  return e;
}

// CCR-5：offer 模式（TransferOffer(11)）事件 —— payloadState="offer"，尚未开始传输
function offerEvent(tid: number, size: number, name: string): NetEvent {
  const e: NetEvent = {
    type: 'payloadTransfer', deviceId: DEV, payloadTransferId: tid, payloadSize: size,
    payloadDirection: 'receive', payloadState: 'offer' as PayloadState, payloadFileName: name
  };
  return e;
}

export default function payloadControllerTest(): void {
  describe('PayloadControllerInvariantsTest', () => {

    // ---- ② payloadSize>0 ∧ payloadTransferId==0 不建条目 ----

    it('TestPayloadController_declaredButNotStarted_createsNoEntry', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(transferEvent(0, 4096, 'started'));
      expect(c.payloads.length).assertEqual(0);
      expect(rec.hasLog('no entry created')).assertTrue();
    });

    it('TestPayloadController_zeroTidAndZeroSize_isSilentNoop', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer({ type: 'payloadTransfer', deviceId: DEV, payloadTransferId: 0, payloadSize: 0 });
      expect(c.payloads.length).assertEqual(0);
      expect(rec.logs.length).assertEqual(0);
    });

    it('TestPayloadController_validTid_createsEntryNewestFirst', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(transferEvent(1, 100, 'started'));
      c.handlePayloadTransfer(transferEvent(2, 100, 'started'));
      expect(c.payloads.length).assertEqual(2);
      expect(c.payloads[0].transferId).assertEqual(2);
    });

    it('TestPayloadController_sameTidUpdatesInsteadOfDuplicating', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(transferEvent(7, 100, 'started'));
      c.handlePayloadTransfer(transferEvent(7, 100, 'progress'));
      expect(c.payloads.length).assertEqual(1);
      expect(c.payloads[0].state).assertEqual('progress');
    });

    // ---- ④ failInflightReceives 终态兜底 ----

    it('TestPayloadController_failInflightReceives_marksActiveReceiveFailed', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.payloads = [transfer(1, DEV, 'receive', 'started'), transfer(2, DEV, 'receive', 'progress')];
      c.failInflightReceives(DEV, 'disconnected');
      expect(c.payloads[0].state).assertEqual('failed');
      expect(c.payloads[1].state).assertEqual('failed');
    });

    it('TestPayloadController_failInflightReceives_leavesSendAndSettledAlone', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.payloads = [transfer(1, DEV, 'send', 'progress'), transfer(2, DEV, 'receive', 'finished')];
      c.failInflightReceives(DEV, 'disconnected');
      expect(c.payloads[0].state).assertEqual('progress');
      expect(c.payloads[1].state).assertEqual('finished');
    });

    it('TestPayloadController_failInflightReceives_isDeviceScoped', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.payloads = [transfer(1, DEV, 'receive', 'progress'), transfer(2, DEV2, 'receive', 'progress')];
      c.failInflightReceives(DEV, 'disconnected');
      expect(c.payloads[0].state).assertEqual('failed');
      expect(c.payloads[1].state).assertEqual('progress');
    });

    it('TestPayloadController_failInflightReceives_emptyDeviceIdIsNoop', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.payloads = [transfer(1, DEV, 'receive', 'progress')];
      c.failInflightReceives('', 'disconnected');
      expect(c.payloads[0].state).assertEqual('progress');
    });

    // ---- ① 终态以 transferId 为键（非本批次终态不得动队列） ----

    it('TestPayloadController_settled_ignoresForeignTransferId', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.sendBusyId = 42;
      c.sendQueue = [{ cachePath: '/tmp/a', fileName: 'a.bin' }];
      c.sendTotal = 0;
      c.onSendPayloadSettled(999, 'finished', 0);   // 非本批次
      expect(c.sendBusyId).assertEqual(42);          // 忙标记未被清
      expect(c.sendQueue.length).assertEqual(1);     // 队列未推进
      expect(rec.hasLog('send file done')).assertFalse();
    });

    it('TestPayloadController_settled_matchingFinishedAdvancesAndCounts', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.sendBusyId = 42;
      c.sendInflightJob = { cachePath: '/tmp/a', fileName: 'a.bin' };
      c.sendQueue = [];
      c.sendTotal = 0;                               // 绕开需 $r 的批次完成 toast 分支（见文件头）
      c.onSendPayloadSettled(42, 'finished', 0);
      expect(c.sendBusyId).assertEqual(-1);
      expect(c.sendOkCount).assertEqual(1);
      expect(rec.hasLog('send file done')).assertTrue();
    });

    it('TestPayloadController_settled_matchingFailedDoesNotCountOk', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.sendBusyId = 42;
      c.sendInflightJob = { cachePath: '/tmp/a', fileName: 'a.bin' };
      c.sendQueue = [];
      c.sendTotal = 0;
      c.onSendPayloadSettled(42, 'failed', 110);
      expect(c.sendOkCount).assertEqual(0);
      expect(rec.hasLog('send file failed')).assertTrue();
    });

    // ---- 队列清账 ----

    it('TestPayloadController_forgetSendQueue_clearsOnlyMatchingTarget', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.sendTarget = DEV;
      c.sendQueue = [{ cachePath: '/tmp/a', fileName: 'a.bin' }];
      c.sendBusyId = 7;
      c.forgetSendQueue(DEV2);                       // 别的设备 ⇒ 不动
      expect(c.sendBusyId).assertEqual(7);
      expect(c.sendQueue.length).assertEqual(1);
      c.forgetSendQueue(DEV);                        // 本目标 ⇒ 全清
      expect(c.sendBusyId).assertEqual(-1);
      expect(c.sendQueue.length).assertEqual(0);
      expect(c.sendTarget).assertEqual('');
    });

    it('TestPayloadController_pumpSendQueue_targetOfflineDropsQueue', 0, () => {
      const rec: Rec = new Rec();
      rec.connected = [];
      const c: PayloadController = controller(rec);
      c.sendTarget = DEV;
      c.sendQueue = [{ cachePath: '/tmp/a', fileName: 'a.bin' }];
      c.sendTotal = 3;
      c.pumpSendQueue();
      expect(c.sendQueue.length).assertEqual(0);
      expect(c.sendTotal).assertEqual(0);
      expect(rec.hasLog('send queue cleared on disconnect')).assertTrue();
    });

    it('TestPayloadController_pumpSendQueue_emptyQueueIsNoop', 0, () => {
      const rec: Rec = new Rec();
      rec.connected = [DEV];
      const c: PayloadController = controller(rec);
      c.sendTarget = DEV;
      c.pumpSendQueue();
      expect(c.sendBusyId).assertEqual(-1);
      expect(rec.logs.length).assertEqual(0);
    });

    // ---- ③ 文件名净化（不变量：单一来源 = PayloadHistory.safeFileName，此处经 sanitizeFileName 委托） ----

    it('TestPayloadController_sanitizeFileName_stripsPathTraversal', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      const out: string = c.sanitizeFileName('../../etc/passwd', 5);
      expect(out.includes('/')).assertFalse();
      expect(out.includes('..')).assertFalse();
      expect(out.length > 0).assertTrue();
    });

    it('TestPayloadController_sanitizeFileName_emptyFallsBackToTransferId', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      const out: string = c.sanitizeFileName('', 5);
      expect(out.includes('5')).assertTrue();
    });

    // ---- CCR-5：offer 模式（TransferOffer(11) → accept/reject；超时自动接受由 native 负责） ----

    it('TestPayloadController_offerCreatesPendingEntryWithoutBatch', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(offerEvent(31, 512, 'a.bin'));
      expect(c.payloads.length).assertEqual(1);
      expect(c.payloads[0].state).assertEqual('offer');
      expect(c.payloads[0].fileName).assertEqual('a.bin');
      expect(c.payloads[0].size).assertEqual(512);
      expect(c.batches.length).assertEqual(0);   // 未开始接收 ⇒ 不建批（否则 0/N 批头常驻）
      expect(c.history.length).assertEqual(0);   // 非终态 ⇒ 不进历史
    });

    it('TestPayloadController_offerThenStartedTransitionsInPlace', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(offerEvent(32, 512, 'b.bin'));
      c.handlePayloadTransfer(transferEvent(32, 512, 'started'));
      expect(c.payloads.length).assertEqual(1);
      expect(c.payloads[0].state).assertEqual('started');
    });

    it('TestPayloadController_acceptOfferWithoutNativeOfferFailsLoudly', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(offerEvent(33, 512, 'c.bin'));
      c.acceptOffer(c.payloads[0]);
      // 无 native offer（未起栈/已超时自动接受）⇒ false：状态不变 + 用户可见提示（不静默）
      expect(c.payloads[0].state).assertEqual('offer');
      expect(rec.hasLog('offer accept failed')).assertTrue();
      expect(rec.toasts.length >= 1).assertTrue();
    });

    it('TestPayloadController_acceptOfferIgnoresNonOfferState', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(transferEvent(34, 100, 'started'));
      c.acceptOffer(c.payloads[0]);
      expect(c.payloads[0].state).assertEqual('started');
      expect(rec.hasLog('offer accepted')).assertFalse();
    });

    it('TestPayloadController_rejectOfferLeavesTerminalToNativeEvent', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(offerEvent(35, 512, 'd.bin'));
      c.rejectOffer(c.payloads[0]);
      // 状态由 native 的 TransferDone(cancelled) 收口；本地只发请求 + 记日志
      expect(c.payloads[0].state).assertEqual('offer');
      expect(rec.hasLog('offer rejected')).assertTrue();
    });
  });
    // ---- P0-A3 排序/竞态保护（事件回调 async 不 await ⇒ 迟到事件不得改终态） ----

    it('TestPayloadController_lateProgressAfterFinished_keepsTerminalState', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(transferEvent(11, 100, 'started'));
      c.handlePayloadTransfer(transferEvent(11, 100, 'finished'));
      c.handlePayloadTransfer(transferEvent(11, 40, 'progress'));   // 迟到：进度落后于终态
      const p: PayloadTransfer | undefined = c.payloads.find((x: PayloadTransfer): boolean => x.transferId === 11);
      expect(p !== undefined).assertTrue();
      expect(p!.state).assertEqual('finished');
      expect(rec.hasLog('late event ignored')).assertTrue();
    });

    it('TestPayloadController_lateCancelledAfterFinished_keepsFirstTerminal', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(transferEvent(12, 100, 'started'));
      c.handlePayloadTransfer(transferEvent(12, 100, 'finished'));
      c.handlePayloadTransfer(transferEvent(12, 100, 'cancelled'));
      const p: PayloadTransfer | undefined = c.payloads.find((x: PayloadTransfer): boolean => x.transferId === 12);
      expect(p!.state).assertEqual('finished');
    });

    it('TestPayloadController_bytesDoneIsMonotonic', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(transferEvent(13, 100, 'started'));
      c.handlePayloadTransfer(progressEvent(13, 100, 80));
      c.handlePayloadTransfer(progressEvent(13, 100, 30));   // 迟到的小进度
      const p: PayloadTransfer | undefined = c.payloads.find((x: PayloadTransfer): boolean => x.transferId === 13);
      expect(p!.bytesDone).assertEqual(80);
    });

    it('TestPayloadController_duplicateFinished_settlesOnce', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(transferEvent(14, 100, 'started'));
      c.handlePayloadTransfer(transferEvent(14, 100, 'finished'));
      c.handlePayloadTransfer(transferEvent(14, 100, 'finished'));
      const inHistory: number = c.history.filter((h: PayloadTransfer): boolean => h.transferId === 14).length;
      expect(inHistory).assertEqual(1);
    });

    // MSG234 负向分支的**可自动化**部分：权限申请永不返回 ⇒ 必须超时（3.5s）降级，绝不让保存链挂住。
    // 真机侧仍缺「系统弹框/撤销权限」那一步（需人工在设置里撤销「图片和视频」后收一张图）。
    it('TestPayloadController_permRequestNeverResolves_degradesAfterTimeout', 0, async () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.hostFilesDir = (): string => '/tmp/kdc';
      // 未授权 + 申请永不 resolve（模拟「弹框被忽略/系统不弹」）
      c.checkWritePermission = (_name: string): boolean => false;
      c.requestWritePermission = (_name: string): Promise<boolean> => new Promise<boolean>((_res) => {
      });
      let returned: boolean = false;
      const t: PayloadTransfer = transfer(20, DEV, 'receive', 'finished');
      t.fileName = 'f20.png';        // 媒体名才会走「申请一次权限」分支（.bin 属非媒体，直接降级）
      await c.savePayload(t).then((): void => {
        returned = true;
      }).catch((): void => {
        returned = true;
      });
      expect(returned).assertTrue();                                   // 绝不允许挂住
      expect(rec.hasLog('media permission requested once: granted=false')).assertTrue();
    });

    it('TestPayloadController_saveAfterDiscard_isNoop', 0, () => {
      const rec: Rec = new Rec();
      const c: PayloadController = controller(rec);
      c.handlePayloadTransfer(transferEvent(15, 100, 'started'));
      c.handlePayloadTransfer(transferEvent(15, 100, 'finished'));
      const p: PayloadTransfer | undefined = c.payloads.find((x: PayloadTransfer): boolean => x.transferId === 15);
      expect(p !== undefined).assertTrue();
      c.discardPayload(p!);
      expect(c.payloads.filter((x: PayloadTransfer): boolean => x.transferId === 15).length).assertEqual(0);
      c.savePayload(p!);
      expect(rec.hasLog('already discarded')).assertTrue();
    });

}
