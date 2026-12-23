'use strict';

/**
 * Cópias de segurança automáticas do armazenamento próprio.
 *
 * Roda dentro do gateway, sem depender de agendador no computador do dono:
 *   • cópia incremental por hardlink (rsync --link-dest): só o que mudou ocupa
 *     espaço novo, então 7 cópias diárias não custam 7 vezes o disco;
 *   • conferência ao final: quantidade de arquivos e soma dos tamanhos da cópia
 *     comparadas com a origem — o estado "concluído" nunca é inventado;
 *   • retenção: as N cópias mais novas ficam, as antigas saem;
 *   • estado em arquivo (sobrevive a reinício) e exposto em /v1/status, para o
 *     FortesDrive avisar quando a última cópia ficou velha ou falhou.
 *
 * Nada aqui altera a origem: a leitura é sempre somente leitura.
 */

const fsp = require('node:fs/promises');
const path = require('node:path');
const { spawn } = require('node:child_process');

const SOURCE = process.env.BACKUP_SOURCE || '/data';
const DEST = process.env.BACKUP_DIR || '/var/lib/fd-gateway/backup';
const STATUS_FILE = process.env.BACKUP_STATUS_FILE || '/var/lib/fd-gateway/status/backup.json';
const KEEP = Math.max(1, Number(process.env.BACKUP_KEEP || 7));
const INTERVAL_HOURS = Math.max(1, Number(process.env.BACKUP_INTERVAL_HOURS || 24));
const ENABLED = String(process.env.BACKUP_ENABLED || 'true') !== 'false';
// A primeira cópia espera o servidor assentar (evita copiar durante a instalação).
const FIRST_DELAY_MS = Number(process.env.BACKUP_FIRST_DELAY_MIN || 15) * 60 * 1000;

function emptyStatus() {
  return {
    enabled: ENABLED,
    running: false,
    ok: null,
    verified: null,
    reason: null,
    startedAt: null,
    finishedAt: null,
    durationSec: null,
    target: null,
    files: null,
    bytes: null,
    message: null,
    keep: KEEP,
    intervalHours: INTERVAL_HOURS,
    nextRunAt: null,
    snapshots: [],
  };
}

let status = emptyStatus();
let timer = null;

async function readStatus() {
  try {
    const raw = await fsp.readFile(STATUS_FILE, 'utf8');
    const saved = JSON.parse(raw);
    // `running` é sempre do processo vivo: um reinício no meio da cópia não
    // pode deixar o estado travado em "copiando".
    status = { ...emptyStatus(), ...saved, running: false };
  } catch {
    // Primeira execução: ainda não há arquivo de estado.
  }
  return status;
}

async function writeStatus(patch) {
  status = { ...status, ...patch };
  try {
    await fsp.mkdir(path.dirname(STATUS_FILE), { recursive: true });
    await fsp.writeFile(STATUS_FILE, JSON.stringify(status, null, 2));
  } catch (error) {
    console.error('[backup] não foi possível gravar o estado: ' + error.message);
  }
  return status;
}

/** Soma quantidade e bytes de uma pasta, sem seguir links. */
async function measure(root) {
  let files = 0;
  let bytes = 0;
  const walk = async (dir) => {
    let entries;
    try {
      entries = await fsp.readdir(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        await walk(full);
        continue;
      }
      if (!entry.isFile()) continue;
      files += 1;
      try {
        bytes += (await fsp.stat(full)).size;
      } catch {
        // Arquivo removido no meio da leitura: a conferência acusa a diferença.
      }
    }
  };
  await walk(root);
  return { files, bytes };
}

async function snapshots() {
  try {
    const entries = await fsp.readdir(DEST, { withFileTypes: true });
    return entries
      .filter((entry) => entry.isDirectory() && /^\d{4}-\d{2}-\d{2}T/.test(entry.name))
      .map((entry) => entry.name)
      .sort()
      .reverse();
  } catch {
    return [];
  }
}

function rsync(from, to, linkDest) {
  return new Promise((resolve) => {
    const args = ['-a', '--delete', '--numeric-ids'];
    if (linkDest) args.push('--link-dest=' + linkDest);
    args.push(from + '/', to + '/');
    const child = spawn('rsync', args, { stdio: ['ignore', 'ignore', 'pipe'] });
    let stderr = '';
    child.stderr.on('data', (chunk) => {
      stderr += chunk.toString();
    });
    child.on('error', (error) => resolve({ code: -1, stderr: error.message }));
    child.on('close', (code) => resolve({ code, stderr: stderr.trim().slice(-800) }));
  });
}

async function prune(keep) {
  const all = await snapshots();
  for (const old of all.slice(keep)) {
    await fsp.rm(path.join(DEST, old), { recursive: true, force: true }).catch(() => {});
  }
  return snapshots();
}

async function runOnce(reason) {
  if (!ENABLED || status.running) return status;

  const startedAt = new Date();
  // Com milissegundos: dois pedidos de cópia no mesmo segundo não se sobrescrevem.
  const stamp = startedAt.toISOString().replace(/[:.]/g, '-').slice(0, 23);
  const target = path.join(DEST, stamp);
  const label = reason || 'agendada';

  await writeStatus({
    running: true,
    reason: label,
    startedAt: startedAt.toISOString(),
    finishedAt: null,
    ok: null,
    verified: null,
    message: 'Copiando…',
  });

  try {
    await fsp.mkdir(target, { recursive: true });
    const previous = (await snapshots()).find((name) => name !== stamp);
    const result = await rsync(SOURCE, target, previous ? path.join(DEST, previous) : null);
    if (result.code !== 0) throw new Error(result.stderr || 'rsync terminou com código ' + result.code);

    const [origin, copy] = await Promise.all([measure(SOURCE), measure(target)]);
    const verified = origin.files === copy.files && origin.bytes === copy.bytes;
    const finishedAt = new Date();
    const list = await prune(KEEP);

    return writeStatus({
      running: false,
      ok: true,
      verified,
      finishedAt: finishedAt.toISOString(),
      durationSec: Math.round((finishedAt - startedAt) / 1000),
      target: path.basename(target),
      files: copy.files,
      bytes: copy.bytes,
      snapshots: list.slice(0, KEEP),
      nextRunAt: new Date(finishedAt.getTime() + INTERVAL_HOURS * 3600 * 1000).toISOString(),
      message: verified
        ? 'Cópia concluída e conferida.'
        : 'Cópia concluída, mas a origem mudou durante a cópia e a conferência não fechou.',
    });
  } catch (error) {
    const finishedAt = new Date();
    // Cópia pela metade não fica no disco fingindo ser um ponto de restauração.
    await fsp.rm(target, { recursive: true, force: true }).catch(() => {});
    console.error('[backup] falhou: ' + error.message);
    return writeStatus({
      running: false,
      ok: false,
      verified: false,
      finishedAt: finishedAt.toISOString(),
      durationSec: Math.round((finishedAt - startedAt) / 1000),
      snapshots: await snapshots(),
      nextRunAt: new Date(finishedAt.getTime() + INTERVAL_HOURS * 3600 * 1000).toISOString(),
      message: 'A cópia não foi concluída: ' + error.message,
    });
  }
}

function schedule(delayMs) {
  if (!ENABLED) return;
  clearTimeout(timer);
  timer = setTimeout(async () => {
    await runOnce('agendada');
    schedule(INTERVAL_HOURS * 3600 * 1000);
  }, delayMs);
  if (timer.unref) timer.unref();
}

/** Estado atual da cópia, publicado em /v1/status. */
function view() {
  return { ...status, source: SOURCE, destination: DEST };
}

async function start() {
  await readStatus();
  if (!ENABLED) {
    await writeStatus({ message: 'Cópias automáticas desligadas (BACKUP_ENABLED=false).' });
    return;
  }
  const next = status.nextRunAt ? new Date(status.nextRunAt).getTime() : 0;
  schedule(next ? Math.max(0, next - Date.now()) : FIRST_DELAY_MS);
  console.log(
    '[backup] ativo: ' + SOURCE + ' → ' + DEST +
    ', a cada ' + INTERVAL_HOURS + 'h, mantendo ' + KEEP + ' cópia(s)'
  );
}

module.exports = { start, runOnce, view };