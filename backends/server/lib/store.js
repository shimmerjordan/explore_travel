'use strict';

// 把一小份数据存成一个 JSON 文件：攒一会儿再写，写新文件再改名。
//
// 全部数据只有几 MB，常驻内存就好，用不着数据库。攒着写是因为每次都要写整份，而来的
// 常常是一阵一阵的；断电最多丢最近这几秒，App 下次同步发现服务器上的比自己的旧，会再交一遍。

const fs = require('node:fs');
const path = require('node:path');
const log = require('./log');

class JsonStore {
  /**
   * @param {string} file 文件的绝对路径
   * @param {*} initial 文件不存在或读不出来时用它
   * @param {number} [debounceMs] 攒多久写一次
   */
  constructor(file, initial, debounceMs = 5000) {
    this.file = file;
    this.debounceMs = debounceMs;
    this._timer = null;
    this._dirty = false;
    this._writing = null;
    this.data = initial;
    try {
      this.data = JSON.parse(fs.readFileSync(file, 'utf8'));
      log.info('store', `loaded ${path.basename(file)}`);
    } catch (e) {
      if (e.code !== 'ENOENT') {
        log.warn('store', `${path.basename(file)} unreadable (${e.message}); starting fresh`);
        // 坏文件挪到一边留着查，别被新的盖掉。
        try { fs.renameSync(file, `${file}.corrupt-${Date.now()}`); } catch {}
      }
    }
  }

  /** 数据改过了，过一会儿写盘。 */
  save() {
    this._dirty = true;
    // unref：不为了等这次写盘拦着进程退出，退出前会专门调 flush。
    this._timer ??= setTimeout(() => this.flush(), this.debounceMs).unref();
  }

  /**
   * 马上写完再返回。写盘不占着主线程：同一个进程里还有组队的消息要转。
   * @returns {Promise<boolean>} 盘上是不是最新的了
   */
  async flush() {
    clearTimeout(this._timer);
    this._timer = null;
    // 同时只写一份，不然两份会往同一个临时文件里掺。
    while (this._writing) await this._writing;
    if (!this._dirty) return true;
    this._dirty = false;
    this._writing = this._write();
    const ok = await this._writing;
    this._writing = null;
    // 磁盘满了之类的，过会儿再试，别等到下次有人交成绩。
    if (!ok) this.save();
    return ok;
  }

  async _write() {
    const tmp = `${this.file}.tmp`;
    try {
      const text = JSON.stringify(this.data);
      await fs.promises.mkdir(path.dirname(this.file), { recursive: true });
      const f = await fs.promises.open(tmp, 'w');
      try {
        await f.writeFile(text);
        // 先落到盘上再改名，不然断电后可能剩一个空文件。
        await f.sync();
      } finally {
        await f.close();
      }
      await fs.promises.rename(tmp, this.file);
      return true;
    } catch (e) {
      log.error('store', `flush ${path.basename(this.file)} failed: ${e.message}`);
      return false;
    }
  }
}

module.exports = { JsonStore };
