// =====================================================================
//  MTDesk - Controllo e installazione degli aggiornamenti
// ---------------------------------------------------------------------
//  COSA FA
//  All'avvio, dopo qualche secondo, MTDesk legge un piccolo file pubblico:
//
//      https://github.com/Dario-97-it/mtdesk/releases/latest/download/version.json
//
//  (e' un "asset" dell'ultima Release su GitHub). Dentro c'e' l'ultima
//  versione disponibile e i link ai pacchetti. Se la versione e' piu'
//  recente di quella in esecuzione, nella schermata principale compare un
//  cartellino "E' disponibile una nuova versione" con il pulsante
//  "Aggiorna ora".
//
//  Premendo "Aggiorna ora":
//   - Windows: scarica MTDesk-windows-x86_64-install.exe e lo avvia.
//     L'installer mostra la sua schermata e si eleva da solo (UAC) alla
//     conferma; sostituisce la versione vecchia (chiude da solo l'istanza
//     in uso).
//   - Ubuntu:  scarica mtdesk-ubuntu-amd64.deb e lo installa con pkexec
//     (una sola richiesta di password), poi riavvia il programma.
//   Se qualcosa non va (rete assente, permessi negati, pacchetto non
//   raggiungibile) NON lascia l'utente a mani vuote: ripiega aprendo il
//   browser sulla pagina di download.
//
//  PRIVACY
//  L'unica cosa che esce dal PC e' la lettura di un file pubblico e, se
//  l'utente sceglie di aggiornare, lo scaricamento del pacchetto pubblico:
//  nessun dato del computer del cliente viene inviato. Se GitHub e'
//  irraggiungibile non succede nulla: nessun errore a schermo, nessun
//  rallentamento all'avvio.
//
//  PERCHE' UN FILE A PARTE (fuori dai file di RustDesk)
//  MTDesk e' un fork di RustDesk: tenere questo codice separato evita
//  conflitti quando si aggiorna il codice di partenza. L'aggiornamento
//  automatico ORIGINALE di RustDesk (src/updater.rs) resta SPENTO di
//  proposito: puntava ai server di RustDesk e scaricherebbe RustDesk al
//  posto di MTDesk.
//
//  PER PUBBLICARE UNA NUOVA VERSIONE
//  Si pubblica una Release su GitHub con i 3 pacchetti e il file
//  version.json aggiornato (campo "version"). Vedi docs/README.md.
// =====================================================================

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';

// ---------------------------------------------------------------------
//  Indirizzi e nomi fissi
// ---------------------------------------------------------------------

/// Il file con il numero dell'ultima versione, pubblicato come "asset"
/// dell'ultima Release su GitHub. Finche' non esiste nessuna Release il
/// link da' 404 e il controllo si limita a non fare nulla (nessun errore).
const String kMTDeskVersionJsonUrl =
    'https://github.com/Dario-97-it/mtdesk/releases/latest/download/version.json';

/// Pagina delle release. Usata come ripiego se il file JSON non contiene
/// un link valido, cosi' il pulsante porta sempre da qualche parte.
const String kMTDeskReleasesUrl =
    'https://github.com/Dario-97-it/mtdesk/releases/latest';

/// Nomi dei pacchetti da scaricare. Coincidono con quelli prodotti da
/// build.py e con i link dentro version.json.
const String _kFileWindows = 'MTDesk-windows-x86_64-install.exe';
const String _kFileUbuntu = 'mtdesk-ubuntu-amd64.deb';

/// Quanto aspettiamo al massimo la risposta di GitHub per il CONTROLLO.
/// Volutamente corto: se la rete del cliente e' lenta ci arrendiamo subito.
const Duration _kTimeoutRete = Duration(seconds: 5);

/// Timeout, piu' lungo, per lo SCARICAMENTO del pacchetto (decine di MB).
const Duration _kTimeoutScaricamento = Duration(seconds: 30);

/// Piccolo ritardo dopo l'avvio, per non rubare banda e CPU mentre il
/// programma si sta ancora collegando al centralino.
const Duration _kRitardoAvvio = Duration(seconds: 3);

// ---------------------------------------------------------------------
//  Stato osservabile, letto dalla schermata principale
// ---------------------------------------------------------------------

/// Numero della versione nuova trovata su GitHub (per esempio "1.4.10").
/// Resta vuoto se non ci sono aggiornamenti o se il controllo e' fallito:
/// finche' e' vuoto il cartellino non compare.
final RxString mtdeskNewVersion = ''.obs;

/// Indirizzo da cui scaricare il pacchetto per QUESTO sistema (l'installer
/// per Windows, il .deb per Ubuntu).
final RxString mtdeskUpdateDownloadUrl = ''.obs;

/// Indirizzo della pagina con l'elenco delle novita' (il link "Novita'").
final RxString mtdeskUpdateChangelogUrl = ''.obs;

/// Vero mentre e' in corso uno scaricamento/installazione: il cartellino
/// mostra lo stato e nasconde il pulsante, cosi' non si avvia due volte.
final RxBool mtdeskUpdateInCorso = false.obs;

/// Avanzamento dello scaricamento, da 0 a 1 (resta 0 se il server non
/// dichiara la dimensione del file).
final RxDouble mtdeskUpdateProgress = 0.0.obs;

/// Testo di stato ("Scaricamento aggiornamento...", "Installazione...").
final RxString mtdeskUpdateStato = ''.obs;

// ---------------------------------------------------------------------
//  Confronto fra due numeri di versione
// ---------------------------------------------------------------------

/// Estrae i numeri da una stringa di versione: "1.4.10" diventa [1, 4, 10].
///
/// Prende SOLO il primo gruppo di numeri separati da punti e butta via tutto
/// il resto: "v1.4.10" diventa [1, 4, 10] e "1.4.9-beta1" diventa [1, 4, 9].
/// E' importante: se contassimo anche l'1 finale di "-beta1", quella versione
/// risulterebbe piu' recente di "1.4.9", e il cliente vedrebbe un avviso di
/// aggiornamento che non esiste.
List<int> _pezziVersione(String v) {
  final trovato = RegExp(r'\d+(?:\.\d+)*').firstMatch(v);
  if (trovato == null) return <int>[];
  return trovato
      .group(0)!
      .split('.')
      .map((p) => int.tryParse(p) ?? 0)
      .toList();
}

/// Confronta due versioni numero per numero.
/// Restituisce  1 se [a] e' piu' recente di [b],
///             -1 se e' piu' vecchia,
///              0 se sono uguali.
///
/// Serve perche' un confronto fra testi darebbe il risultato sbagliato:
/// come testo "1.4.9" viene DOPO "1.4.10", mentre come versione e' PRIMA.
int mtdeskConfrontaVersioni(String a, String b) {
  final pa = _pezziVersione(a);
  final pb = _pezziVersione(b);
  final quanti = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < quanti; i++) {
    final va = i < pa.length ? pa[i] : 0;
    final vb = i < pb.length ? pb[i] : 0;
    if (va != vb) return va > vb ? 1 : -1;
  }
  return 0;
}

// ---------------------------------------------------------------------
//  Il controllo
// ---------------------------------------------------------------------

/// Legge la versione di MTDesk attualmente in esecuzione.
Future<String> _versioneInstallata() async {
  try {
    final v = (await bind.mainGetVersion()).trim();
    if (v.isNotEmpty) return v;
  } catch (e) {
    debugPrint('MTDesk aggiornamenti: versione locale non leggibile ($e)');
  }
  // Ripiego: la variabile globale riempita all'avvio da PackageInfo.
  return version.trim();
}

/// Sceglie il link giusto per il sistema su cui stiamo girando.
String _linkPerQuestoSistema(Map<String, dynamic> dati) {
  final download = dati['download'];
  if (download is Map) {
    String? scelto;
    if (isWindows) {
      scelto = download['windows']?.toString();
    } else if (isLinux) {
      scelto = download['ubuntu']?.toString();
    }
    if (scelto != null && scelto.isNotEmpty) return scelto;
  }
  final pagina = dati['notes_url']?.toString() ?? '';
  return pagina.isNotEmpty ? pagina : kMTDeskReleasesUrl;
}

/// Avvia il controllo aggiornamenti. Non blocca mai l'avvio: parte un
/// timer e tutto il resto avviene in sottofondo, dentro un try/catch che
/// inghiotte qualunque problema (rete assente, DNS bloccato, file JSON
/// malformato, GitHub offline, nessuna Release ancora pubblicata...).
void mtdeskCheckUpdate() {
  // Nella versione web non ha senso: si aggiorna ricaricando la pagina.
  if (isWeb) return;

  Timer(_kRitardoAvvio, () async {
    try {
      final risposta = await http
          .get(Uri.parse(kMTDeskVersionJsonUrl),
              headers: const {'User-Agent': 'MTDesk-Updater'})
          .timeout(_kTimeoutRete);
      if (risposta.statusCode != 200) {
        debugPrint(
            'MTDesk aggiornamenti: risposta ${risposta.statusCode}, lascio perdere');
        return;
      }

      final decodificato = jsonDecode(risposta.body);
      if (decodificato is! Map) return;
      final dati = Map<String, dynamic>.from(decodificato);

      final versioneRemota = (dati['version']?.toString() ?? '').trim();
      if (versioneRemota.isEmpty) return;

      final versioneLocale = await _versioneInstallata();
      if (versioneLocale.isEmpty) return;

      if (mtdeskConfrontaVersioni(versioneRemota, versioneLocale) <= 0) {
        debugPrint(
            'MTDesk aggiornamenti: sei aggiornato ($versioneLocale >= $versioneRemota)');
        return;
      }

      final changelog = (dati['notes_url']?.toString() ?? '').trim();

      // Prima i link, per ultimo il numero di versione: e' quest'ultima
      // assegnazione che fa comparire il cartellino, quindi quando compare
      // i link sono sicuramente gia' pronti.
      mtdeskUpdateDownloadUrl.value = _linkPerQuestoSistema(dati);
      mtdeskUpdateChangelogUrl.value =
          changelog.isNotEmpty ? changelog : kMTDeskReleasesUrl;
      mtdeskNewVersion.value = versioneRemota;

      debugPrint(
          'MTDesk aggiornamenti: disponibile $versioneRemota (installata $versioneLocale)');
    } catch (e) {
      // Volutamente silenzioso: un aggiornamento non trovato non e' un
      // problema dell'utente, e il cliente non deve vedere errori.
      debugPrint('MTDesk aggiornamenti: controllo non riuscito ($e)');
    }
  });
}

// ---------------------------------------------------------------------
//  Lo scaricamento del pacchetto
// ---------------------------------------------------------------------

/// Scarica [url] in un file temporaneo di nome [nomeFile], aggiornando la
/// barra di avanzamento. Restituisce il file, oppure null se qualcosa va
/// storto (in quel caso chi chiama ripiega sul browser).
Future<File?> _scaricaPacchetto(String url, String nomeFile) async {
  http.Client? client;
  IOSink? sink;
  try {
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/$nomeFile');
    client = http.Client();
    final req = http.Request('GET', Uri.parse(url));
    req.headers['User-Agent'] = 'MTDesk-Updater';
    // I link "releases/latest/download/..." di GitHub rimbalzano (302) verso
    // la rete di distribuzione: senza seguire i rimbalzi il file non arriva.
    req.followRedirects = true;
    req.maxRedirects = 5;
    final resp = await client.send(req).timeout(_kTimeoutScaricamento);
    if (resp.statusCode != 200) {
      debugPrint('MTDesk aggiornamento: scaricamento HTTP ${resp.statusCode}');
      return null;
    }
    final totale = resp.contentLength ?? 0;
    sink = file.openWrite();
    var ricevuti = 0;
    await for (final blocco in resp.stream) {
      sink.add(blocco);
      ricevuti += blocco.length;
      if (totale > 0) mtdeskUpdateProgress.value = ricevuti / totale;
    }
    await sink.flush();
    await sink.close();
    sink = null;
    return file;
  } catch (e) {
    debugPrint('MTDesk aggiornamento: scaricamento non riuscito ($e)');
    try {
      await sink?.close();
    } catch (_) {}
    return null;
  } finally {
    client?.close();
  }
}

// ---------------------------------------------------------------------
//  L'installazione
// ---------------------------------------------------------------------

/// Avvia l'installazione del pacchetto gia' scaricato. Restituisce true se
/// l'installazione e' stata avviata (su Linux termina il programma e lo
/// riavvia aggiornato; su Windows l'installer prende il controllo).
Future<bool> _avviaInstallazione(File pacchetto) async {
  if (isWindows) {
    // L'installer si occupa di tutto: mostra la propria schermata, si eleva
    // da solo (UAC) alla conferma e sostituisce la versione vecchia (chiude
    // da solo l'eventuale istanza in uso). Lo lanciamo staccato e non
    // chiudiamo noi il programma: cosi', se l'utente annulla l'UAC, MTDesk
    // resta aperto come prima.
    await Process.start(pacchetto.path, const <String>[],
        mode: ProcessStartMode.detached);
    return true;
  }
  if (isLinux) {
    // pkexec chiede la password una volta e installa come amministratore.
    // apt-get aggiorna il pacchetto se il .deb ha una versione piu' alta;
    // il percorso e' assoluto, come apt richiede per un file locale.
    final r = await Process.run(
        'pkexec', ['apt-get', 'install', '-y', pacchetto.path]);
    if (r.exitCode != 0) {
      debugPrint(
          'MTDesk aggiornamento: pkexec/apt uscito con ${r.exitCode}: ${r.stderr}');
      return false;
    }
    // Riavvia il programma aggiornato e chiude questo. Su Linux sostituire il
    // binario mentre gira non e' un problema (la copia vecchia resta in
    // memoria fino alla chiusura).
    try {
      await Process.start('/usr/bin/mtdesk', const <String>[],
          mode: ProcessStartMode.detached);
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 500));
    exit(0);
  }
  return false;
}

/// Punto d'ingresso del pulsante "Aggiorna ora". Scarica e installa; se non
/// riesce, ripiega aprendo il browser sulla pagina di download.
Future<void> mtdeskAggiornaOra() async {
  if (mtdeskUpdateInCorso.value) return;
  // Scaricamento+installazione automatici solo su Windows e Ubuntu desktop.
  // Altrove (o se manca il link) ripieghiamo subito sul browser.
  if (isWeb ||
      !(isWindows || isLinux) ||
      mtdeskUpdateDownloadUrl.value.isEmpty) {
    await mtdeskApriPaginaDownload();
    return;
  }
  mtdeskUpdateInCorso.value = true;
  mtdeskUpdateProgress.value = 0;
  try {
    final nomeFile = isWindows ? _kFileWindows : _kFileUbuntu;
    mtdeskUpdateStato.value = translate('downloading-update');
    final pacchetto =
        await _scaricaPacchetto(mtdeskUpdateDownloadUrl.value, nomeFile);
    if (pacchetto == null) throw 'scaricamento non riuscito';
    mtdeskUpdateStato.value = translate('installing-update');
    final avviato = await _avviaInstallazione(pacchetto);
    if (!avviato) throw 'installazione non avviata';
    // Windows: l'installer prende il controllo da qui. Linux:
    // _avviaInstallazione ha gia' riavviato e terminato il processo.
  } catch (e) {
    debugPrint('MTDesk aggiornamento: $e -> ripiego sul browser');
    await mtdeskApriPaginaDownload();
  } finally {
    mtdeskUpdateInCorso.value = false;
    mtdeskUpdateStato.value = '';
    mtdeskUpdateProgress.value = 0;
  }
}

// ---------------------------------------------------------------------
//  Quello che serve alla schermata principale
// ---------------------------------------------------------------------

/// Testo del cartellino, per esempio:
/// "E' disponibile una nuova versione di MTDesk (1.4.10)."
/// Usa la traduzione gia' presente in src/lang/*.rs, quindi il messaggio
/// resta multilingua senza scrivere frasi fisse in italiano nel codice.
String mtdeskTestoBannerAggiornamento() {
  final nomeApp = bind.mainGetAppNameSync();
  return '${translate("new-version-of-{$nomeApp}-tip")} (${mtdeskNewVersion.value}).';
}

/// Testo mostrato nel cartellino mentre l'aggiornamento e' in corso, per
/// esempio "Scaricamento aggiornamento... 45%".
String mtdeskTestoAvanzamento() {
  final base = mtdeskUpdateStato.value;
  final p = mtdeskUpdateProgress.value;
  if (p > 0 && p < 1 && base == translate('downloading-update')) {
    return '$base ${(p * 100).round()}%';
  }
  return base;
}

/// Link da usare per il "Novita'" sotto il pulsante.
String mtdeskLinkChangelog() {
  final l = mtdeskUpdateChangelogUrl.value;
  return l.isNotEmpty ? l : kMTDeskReleasesUrl;
}

/// Apre il browser di sistema sulla pagina (o sul file) di download.
/// E' il RIPIEGO quando lo scaricamento automatico non riesce.
Future<void> mtdeskApriPaginaDownload() async {
  var indirizzo = mtdeskUpdateDownloadUrl.value;
  if (indirizzo.isEmpty) indirizzo = kMTDeskReleasesUrl;
  try {
    await launchUrl(Uri.parse(indirizzo));
  } catch (e) {
    debugPrint('MTDesk aggiornamenti: browser non apribile ($e)');
  }
}
