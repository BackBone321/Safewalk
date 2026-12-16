/*
 * Safewalk IoT Tracker - LILYGO T-A7670 V3
 * Button SOS + Edge Impulse "help"/"Tabang" keyword SOS + GPS/SMS/Firestore.
 *
 * Voice path (INMP441 @ 16 kHz): continuous EI keyword spotting.
 * On detect -> same research alert path: GPS/LBS + SMS guardians + Firestore.
 *
 * IMPORTANT: INMP441 I2S reuses modem DTR (GPIO25) and RI (GPIO33). Before any
 * AT/HTTP/SMS work the I2S clocks must be stopped and DTR driven LOW again,
 * or the A7670 returns blank responses to every AT command.
 */

// MUST be before the Edge Impulse header (include-once) — frees MFCC RAM on ESP32.
#define EIDSP_QUANTIZE_FILTERBANK 0

#include <HardwareSerial.h>
#include <Preferences.h>
#include <driver/i2s.h>
#include <driver/gpio.h>
#include <math.h>
#include <limits.h>
#include <string.h>
#include <safewalk-voice-help_inferencing.h>

// Board Pin Definitions (LILYGO T-A7670 V3)
#define BOARD_TXD       26  // ESP32 TX (connects to A7670 RXD)
#define BOARD_RXD       27  // ESP32 RX (connects to A7670 TXD)
#define BOARD_PWRKEY    4
#define BOARD_RESET     5
#define BOARD_POWERON   12  // Enables onboard voltage regulator for cellular module
#define BOARD_PIN_DTR   25  // Modem DTR. Held LOW until the microphone takes this pin as I2S WS.
#define BOARD_PIN_RI    33  // Modem RING. Microphone SCK uses this same header pin after boot.

// Tactile Button Pin (header IO14 to GND). GPIO 32 is the microphone data pin.
#define BUTTON_PIN      14

// INMP441 I2S — matches the soldered wiring on this board.
#define I2S_WS          25  // Word Select / LRCLK  -> header IO25
#define I2S_SD          32  // Serial Data          -> header IO32
#define I2S_SCK         33  // Bit Clock / BCLK     -> header IO33
#define I2S_PORT        I2S_NUM_0
#define SAMPLE_RATE     EI_CLASSIFIER_FREQUENCY // Matches Edge Impulse trained sample rate (8kHz / 16kHz)

// 0 = mic/I2S OFF so GPIO25 DTR + GPIO33 RI stay with the A7670 for GNSS/HTTP.
// Voice HELP is disabled. Button SOS still works. Set to 1 to restore the mic.
#ifndef ENABLE_MIC_I2S
#define ENABLE_MIC_I2S  0
#endif

// Serial communication baud rate
#define SERIAL_BAUD     115200
#define MODEM_BAUD      115200

// Cellular Configuration (Will be auto-detected, defaults to Globe)
String activeAPN = "http.globe.com.ph";

// Firebase Configuration (From project setup)
const char FIREBASE_PROJECT_ID[] = "safe-walk1";
const char FIREBASE_API_KEY[] = "AIzaSyDaNNEfa8wqUZbfcsvhThuFo6MDDyTql5k"; // Android API key

// Device Registration Info
const char DEVICE_ID[] = "safewalk_device_001";
const char DEVICE_NAME[] = "LilyGo Tracker 001";

// Emergency SMS recipients come ONLY from this device's Firestore config
// (parentPhoneNumber / guardianPhonesCsv / primaryEmergencyMobile /
// secondaryEmergencyMobile). Cached in RAM + NVS after fetchDeviceConfig().
// Do NOT hardcode guardian numbers — offline SOS uses the last verified cache.
// These numbers receive HELP/SOS SMS only — never routine GPS updates.

// Dynamic variables populated at runtime from SIM (AT+CNUM) and Firestore
String devicePhoneNumber = "";
String dynamicParentPhone = "";
String dynamicGuardianPhonesCsv = "";
String dynamicStudentName = "";
String dynamicDeviceNickname = "";
String dynamicParentUid = "";
String dynamicStudentUid = "";
long dynamicConfigVersion = 0;
bool pendingEmergencySMSCoordinateUpdate = false;
String pendingUpdateTriggerType = "sos";
Preferences sosPrefs;
// Parent number changes: poll Firestore while online (configurable).
#ifndef SAFEWALK_CONFIG_POLL_MS
// 30s: frequent 10s polls steal the modem from the mic and break HELP confirmations.
#define SAFEWALK_CONFIG_POLL_MS 30000UL
#endif

#define TINY_GSM_MODEM_A7672X
#include <TinyGsmClient.h>

// Serial interface for communicating with A7670
HardwareSerial modemSerial(1);

// Serial interface for communicating with the external GPS module (Quectel L76K)
#define BOARD_GPS_TX_PIN    21
#define BOARD_GPS_RX_PIN    22
HardwareSerial gpsSerial(2);

// Real-time continuous GPS tracking state
double globalCurrentLat = 0.0;
double globalCurrentLon = 0.0;
bool globalHasGPSFix = false;                 // true only for satellite GNSS/NMEA fix
unsigned long globalLastFixTime = 0;          // last satellite fix time
unsigned long globalLastLbsTime = 0;          // last cellular LBS time
double globalLbsLat = 0.0;
double globalLbsLon = 0.0;
String globalLocationSource = "none"; // FRESH_GPS | last_known | LBS_APPROXIMATE | none
String gpsNmeaLineBuffer = "";

// Emergency location freshness (do not silently treat stale cache as live GPS).
const unsigned long GPS_FRESH_MAX_MS = 30000UL;       // <=30s = fresh GPS
const unsigned long GPS_RECENT_CACHE_MS = 180000UL;   // <=3min acceptable as last_known
const unsigned long GPS_SOS_FIX_WAIT_MS = 25000UL;    // cold start indoors/window often >8s
const unsigned long GPS_SYNC_INTERVAL_MS = 15000UL;   // poll GNSS + Firestore while walking
const unsigned long GNSS_READY_WAIT_MS = 12000UL;     // wait for +CGNSSPWR: READY!

// Probe results: avoid hammering unsupported AT commands every SOS.
static bool gnssPowerReady = false;
static int8_t gnssInfoCmdSupport = 0;  // 0=unknown, 1=CGNSSINFO, 2=CGPSINFO, -1=neither

// TinyGSM instance (used for GPRS connection only)
TinyGsm modem(modemSerial);

// SOS button: short release → SOS; hold ≥3s while ACTIVE → convert that alert to false_alarm.
static bool sosPressPending = false;
static bool falseAlarmCancelPending = false;
static bool sosCancelRequested = false;         // hold completed during busy SOS — apply after upload
static bool sosSessionActive = false;           // ACTIVE until long-press cancel
static bool pendingFalseAlarmSync = false;      // retry Firestore PATCH when offline
static String activeAlertDocId = "";            // emergency_alerts/{id} to PATCH
static const unsigned long SOS_FALSE_ALARM_HOLD_MS = 3000;
static const unsigned long SOS_BUTTON_DEBOUNCE_MS = 50;

// Duplicate-alert prevention: one confirmed HELP → one emergency dispatch.
// Stay locked until cooldown + sustained quiet + quiet→speech edge for a NEW HELP.
unsigned long lastVoiceTriggerTime = 0;
unsigned long voiceRearmGraceUntilMs = 0;
uint16_t voiceQuietStreak = 0;
uint16_t voiceFreshQuietStreak = 0;           // quiet slices needed before fresh HELP counts
const unsigned long VOICE_COOLDOWN_MS = 20000;        // 20 s after SOS finishes
const uint16_t VOICE_REARM_QUIET_SLICES = 6;          // ~3 s quiet @ 0.5 s/slice (was 8)
const uint16_t VOICE_FRESH_QUIET_SLICES = 2;          // ~1 s quiet before fresh HELP
const unsigned long VOICE_POST_REARM_GRACE_MS = 1500; // was 3000 — shorter leftover ignore
const unsigned long VOICE_REARM_FORCE_MS = 90000;     // force-rearm only after long wait + min quiet
bool voiceDetectorArmed = true;               // voice SOS armed (one-shot latch)
bool emergencyAlertBusy = false;              // blocks concurrent alert/SMS process
bool voiceKeywordCurrentlyActive = false;
bool voiceSliceWasQuiet = true;               // Last classified slice was silence / Noise
bool voiceFreshUtteranceRequired = false;     // after SOS/rearm: ignore stale window
bool voiceSawQuietSinceArm = true;            // require quiet→speech edge after rearm
String lastVoiceKeyword = "HELP";
String lastSmsSubmissionStatus = "none";      // none|failed|submitted|submitted_unconfirmed|delivered|delivery_failed
enum SmsOutcome : uint8_t {
  SMS_OUTCOME_FAIL = 0,
  SMS_OUTCOME_SUBMITTED = 1,            // +CMGS OK, no delivery report yet
  SMS_OUTCOME_DELIVERED = 2,            // +CDS status 0
  SMS_OUTCOME_DELIVERY_FAILED = 3       // +CDS non-zero / permanent fail
};
static SmsOutcome lastSmsOutcome = SMS_OUTCOME_FAIL;
// PH carriers often never return +CDS. Keep this short so SOS reaches all guardians fast.
const unsigned long SMS_DELIVERY_REPORT_WAIT_MS = 2500;

// Edge Impulse continuous keyword spotting (slice API).
// HELP-ONLY SOS. Short "HELP" often scores ~0.69–0.92 on ONE clear slice then dips.
// Instant lock at near-strong (≥0.75 top HELP) — sticky 2-hit only for mid-confidence.
const float HELP_SCORE_MIN = 0.65f;       // mid-confidence sticky path floor
const float HELP_SCORE_NEAR_STRONG = 0.75f; // clear HELP: instant SOS (was sticky-only)
const float HELP_SCORE_INSTANT = 0.80f;   // very clear single-slice lock
const float HELP_SCORE_CONFIRM_FOLLOW = 0.58f; // 2nd hit after a moderate first may be softer
const float VOICE_KEYWORD_MARGIN = 0.12f; // HELP must beat Noise
const float VOICE_LABEL_MARGIN = 0.10f;   // HELP must beat Tabang
const float VOICE_NOISE_MAX = 0.35f;      // mid-confidence absolute Noise cap
const uint8_t VOICE_HITS_REQUIRED = 2;   // sticky hits for mid-confidence only
const unsigned long VOICE_CONFIRM_WINDOW_MS = 2200; // was 3500 — faster sticky confirm
const bool VOICE_ACCEPT_TABANG = false;  // TABANG never triggers SOS
const float VOICE_NOISE_FLOOR_MIN = 400.0f;
const float VOICE_NOISE_FLOOR_MAX = 2600.0f;
const float VOICE_SPEECH_OVER_FLOOR = 1.10f;
const float VOICE_SPEECH_THRESHOLD_MIN = 800.0f;
const float VOICE_SPEECH_THRESHOLD_MAX = 3200.0f;
const float VOICE_SOFT_OVER_FLOOR = 1.03f;
const float VOICE_MID_PEAK_OVER_MEAN = 1.12f;
const float VOICE_MID_SNR_MIN = 1.10f;
const uint8_t VOICE_NOISE_CAL_SLICES = 8;
const unsigned long VOICE_QUIET_LOG_MS = 0;   // 0 = never spam Quiet lines
const unsigned long VOICE_HEARD_LOG_MS = 1200;
const unsigned long VOICE_DIAG_LOG_MS = 800;

// Voice→SOS latency diagnostics (millis timestamps; 0 = unset this event).
static unsigned long voiceDiagT1 = 0; // voice activity begins
static unsigned long voiceDiagT2 = 0; // audio slice available
static unsigned long voiceDiagT3 = 0; // inference starts
static unsigned long voiceDiagT4 = 0; // inference completes
static unsigned long voiceDiagT5 = 0; // HELP classification detected
static unsigned long voiceDiagT6 = 0; // HELP confirmation completed
static unsigned long voiceDiagT7 = 0; // SOS event activated
static unsigned long voiceDiagT8 = 0; // SMS transmission begins
static unsigned long voiceDiagT9 = 0; // SMS transmission result returned
#define MIC_I2S_RIGHT_CHANNEL 1
// INMP441 = 24-bit left-justified in 32-bit slot. Slightly hotter for EI.
#define MIC_I2S_SHIFT 11
const float MIC_AGC_TARGET_RMS = 4500.0f;
const float MIC_AGC_MIN_GAIN = 1.0f;
const float MIC_AGC_MAX_GAIN = 8.0f;
const float MIC_AGC_START_GAIN = 3.5f;
const float MIC_SLICE_SCALE_MAX = 2.0f;
static bool micDiagEnabled = false;     // Serial: MICDIAG on|off

// Boot grace period: prevents any false triggers during startup while hardware/network stabilizes
unsigned long systemBootReadyTime = 0;
const unsigned long BOOT_GRACE_PERIOD_MS = 12000; // ignore voice locks during boot/network settle

// Function Prototypes
void initializeA7670();
bool sendATCommand(const String& cmd, String& response, unsigned long timeout = 1000);
bool setupGPS();
void processGPSStream();
void parseNMEASentence(const String& sentence);
bool queryA7670InternalGNSS(double& lat, double& lon);
bool queryA7670CGPSINFO(double& lat, double& lon);
bool queryA7670CellularLBS(double& lat, double& lon);
bool syncDeviceCoordinatesToFirestore(double lat, double lon);
bool syncNoGpsFixToFirestore();
bool syncDeviceHeartbeatToFirestore();
void processModemNmeaStream();
bool isNmeaFixSentence(const String& sentence);
bool reportSosSyncStatus(const char* status);
bool waitHttpActionResult(int expectedMethod, int& httpCode, int& dataLen,
                          unsigned long timeoutMs);
bool applySosConfigAtomic(long remoteVer, const String& primary,
                          const String& secondary, const String& parentUid,
                          bool forceApply);
void loadSosCacheFromNvs();
void saveSosCacheToNvs();
void saveActiveAlertToNvs();
void clearActiveAlertFromNvs();
void restoreActiveAlertFromNvs();
bool signalDeviceFalseAlarmCancel(const String& docId);
bool getGPSLocation(double& lat, double& lon);
bool isValidLatLon(double lat, double lon);
long parseJsonIntegerField(const String& json, const String& fieldName);
bool convertModemLatLon(double rawLat, const String& ns, double rawLon, const String& ew,
                        double& outLat, double& outLon);
unsigned long gpsFixAgeMs();
unsigned long lbsFixAgeMs();
bool storeSatelliteFix(double lat, double lon, const char* via);
String getField(const String& data, char separator, int index);
bool setupNetwork();
bool triggerFirebaseAlert(double lat, double lon, const String& triggerType = "sos",
                          const String& statusOverride = "active");
bool setupSMS();
bool ensureCellularRegisteredForSms(unsigned long timeoutMs = 45000UL);
bool ensureSmscConfigured();
void logSmsDiagnostics();
bool sendSMSAlert(double lat, double lon, const String& triggerType = "sos");
SmsOutcome sendSMSViaModem(const String& recipient, const String& message, int smsServiceDomain, bool primed = false);
bool sendSMSViaModemWithFallbacks(const String& recipientIntl, const String& message, bool primed = false);
String formatPhoneNumberForSMS(const String& inputRaw);
String formatPhoneNumberLocalPH(const String& intlOrLocal);
String maskPhoneForLog(const String& phone);
bool isValidPhMobileIntl(const String& intl);
int collectConfiguredSmsRecipients(String* outRecipients, int maxRecipients);
bool runManualSmsTest(int recipientIndex);
SmsOutcome waitForSmsDeliveryReport(int expectedMr);
void abortPendingSmsPrompt();
void checkIncomingModemData();
void handleIncomingSMS(int smsIndex);
void flushModemBuffer();
bool fetchDeviceConfig(bool forceApply = false);
bool autoRegisterDeviceInFirestore();
bool ensureAppNetwork(bool forceReopen = false);
bool recoverAppNetworkForHttps(int httpCodeHint = -1);
bool ensureModemResponsive(const char* reason);
bool ensureSimReadyForSms();
void ensureGnssPoweredForSos();
void claimModemBusFromI2S(const char* reason);
void releaseModemBusToI2S();
String parseJsonStringField(const String& json, const String& fieldName);
double parseJsonDoubleField(const String& json, const String& fieldName);
String getNetworkTimeRFC3339();
String detectAPN();

// INMP441 Audio Prototypes
bool initI2SMicrophone();
void recoverMicrophoneListening();
bool checkVoiceHelpTrigger();
void serviceSosButtons();
void triggerEmergencyAlertProcess(const String& triggerSource);
bool patchFalseAlarmToFirestore(const String& docId);
void cancelActiveSosAsFalseAlarm(const char* source);

// I2S <-> modem pin arbitration (GPIO25 DTR / GPIO33 RI shared with mic).
static volatile bool modemOwnsSharedPins = false;
static bool i2sDriverInstalled = false;
static SemaphoreHandle_t modemAtMutex = nullptr;
static volatile bool micPaused = true;
static bool ei_classifier_ready = false;

void setup() {
  Serial.begin(SERIAL_BAUD);
  delay(1000);
  Serial.println("=========================================");
  Serial.println("   Safewalk Tracker starting up...       ");
  Serial.println("=========================================");

  // Last verified SOS recipients survive reboot (no firmware reflash for number changes).
  loadSosCacheFromNvs();

  // GPIO 14 is the wired help switch to GND.
  // GPIO 0 (BOOT) is not an alert button. On this board it sits low beside the modem
  // and was sending a new alert on every twitch.
  pinMode(BUTTON_PIN, INPUT_PULLUP);

  if (modemAtMutex == nullptr) {
    modemAtMutex = xSemaphoreCreateMutex();
  }

  // Initialize hardware serial for modem
  modemSerial.begin(MODEM_BAUD, SERIAL_8N1, BOARD_RXD, BOARD_TXD);

  // Initialize power lines and turn on module
  initializeA7670();

  // Configure GPS
  setupGPS();

  // Connect to Network/APN
  setupNetwork();

  // Initialize Cellular SMS Subsystem (Text mode, GSM charset, SMS parameters)
  setupSMS();

  // Boot location: prefer satellite GNSS, keep LBS only as approximate cache.
  {
    double bootLat = 0.0, bootLon = 0.0;
    bool bootGotGps = false;
    Serial.println("[GPS] Acquiring boot GPS fix...");
    ensureGnssPoweredForSos();
    processGPSStream();
    unsigned long bootGpsStart = millis();
    while (millis() - bootGpsStart < 5000UL) {
      processGPSStream();
      if (globalHasGPSFix && isValidLatLon(globalCurrentLat, globalCurrentLon) &&
          gpsFixAgeMs() <= GPS_FRESH_MAX_MS) {
        bootLat = globalCurrentLat;
        bootLon = globalCurrentLon;
        bootGotGps = true;
        break;
      }
      if (gnssInfoCmdSupport != -1) {
        if (queryA7670InternalGNSS(bootLat, bootLon) ||
            queryA7670CGPSINFO(bootLat, bootLon)) {
          bootGotGps = true;
          break;
        }
      }
      delay(200);
    }

    if (bootGotGps && isValidLatLon(bootLat, bootLon)) {
      globalLocationSource = "FRESH_GPS";
      Serial.printf("[GPS] Boot satellite fix ready: %.5f, %.5f\n", bootLat, bootLon);
      syncDeviceCoordinatesToFirestore(bootLat, bootLon);
    } else {
      Serial.println("[GPS] Boot satellite fix unavailable — warming LBS cache...");
      if (queryA7670CellularLBS(bootLat, bootLon)) {
        globalLbsLat = bootLat;
        globalLbsLon = bootLon;
        globalLastLbsTime = millis();
        globalHasGPSFix = false;
        globalLocationSource = "LBS_APPROXIMATE";
        Serial.printf("[GPS] Boot LBS ready (approximate): %.5f, %.5f\n", bootLat, bootLon);
        // Presence only — syncDeviceCoordinatesToFirestore skips LBS map overwrite.
        syncDeviceHeartbeatToFirestore();
      } else {
        Serial.println("[GPS] Boot LBS unavailable — continuous loop will keep seeking GPS.");
      }
    }
  }

#if ENABLE_MIC_I2S
  // Initialize INMP441 I2S Microphone + Edge Impulse continuous classifier
  initI2SMicrophone();
  recoverMicrophoneListening();
#else
  // Mic disconnected in firmware: keep DTR LOW / RI as GPIO so GPS can use the modem.
  pinMode(BOARD_PIN_DTR, OUTPUT);
  digitalWrite(BOARD_PIN_DTR, LOW);
  pinMode(BOARD_PIN_RI, INPUT);
  i2sDriverInstalled = false;
  ei_classifier_ready = false;
  micPaused = true;
  Serial.println("[GPS] MIC/I2S disabled (ENABLE_MIC_I2S=0) — DTR/RI free for GNSS.");
#endif

  systemBootReadyTime = millis();
#if ENABLE_MIC_I2S
  Serial.println("System Ready. Button SOS + voice HELP active.");
#else
  Serial.println("System Ready. Button SOS active. Voice HELP off (mic disabled for GPS).");
#endif
  // If Serial still shows maps.google / "SAFEWALK SOS! HELP from" / CMS quirk,
  // this board is still running the OLD flash — re-upload this .ino.
  Serial.println("[SMS] FW build: short-HELP-no-URL + PS-SMS fallback (Smart LTE)");
  Serial.println("[VOICE] Mic SOS is HELP-only (TABANG disabled). Speak HELP clearly.");
  Serial.println("[VOICE] Serial: REC help|tabang|noise | TESTSMS | CFGSYNC | MICDIAG on|off");
  Serial.printf("[VOICE] Model %s v%d @ %d Hz | labels:",
                EI_CLASSIFIER_PROJECT_NAME,
                EI_CLASSIFIER_PROJECT_DEPLOY_VERSION,
                EI_CLASSIFIER_FREQUENCY);
  for (size_t i = 0; i < EI_CLASSIFIER_LABEL_COUNT; i++) {
    Serial.printf(" [%s]", ei_classifier_inferencing_categories[i]);
  }
  Serial.println();
}

// GPIO14: decide short vs long on hold/release — never SOS on initial press.
// Short release (<3s) → SOS once. Hold ≥3s while ACTIVE/busy → convert that alert to false_alarm.
// Must stay callable during GPS/SMS/HTTP waits so cancel is not missed.
void serviceSosButtons() {
  static int lastRaw = HIGH;
  static unsigned long changeMs = 0;
  static bool pressed = false;
  static bool actionLatched = false;   // one action per physical press
  static bool longPressLatched = false;
  static unsigned long pressStartMs = 0;
  static bool inited = false;

  unsigned long now = millis();
  if (!inited) {
    lastRaw = digitalRead(BUTTON_PIN);
    changeMs = now;
    pressed = (lastRaw == LOW);
    inited = true;
  }

  int raw = digitalRead(BUTTON_PIN);
  if (raw != lastRaw) {
    lastRaw = raw;
    changeMs = now;
  }
  if ((now - changeMs) < SOS_BUTTON_DEBOUNCE_MS) return;

  if (raw == LOW) {
    if (!pressed) {
      pressed = true;
      actionLatched = false;
      longPressLatched = false;
      pressStartMs = now;
      Serial.println(
          "\n[BUTTON] Pressed — short = SOS, hold ≥3s while ACTIVE = false alarm.");
    } else if (!actionLatched && !longPressLatched &&
               (now - pressStartMs) >= SOS_FALSE_ALARM_HOLD_MS) {
      longPressLatched = true;
      actionLatched = true;
      // Recover alert id from NVS if RAM session was lost (reboot / late hold).
      restoreActiveAlertFromNvs();
      // Always latch cancel — if id unknown, parent cancels latest ACTIVE for device.
      if (activeAlertDocId.length() == 0) {
        activeAlertDocId = "LATEST";
      }
      sosSessionActive = true;
      sosCancelRequested = true;
      falseAlarmCancelPending = true;
      Serial.printf(
          "[BUTTON] Held 3s — FALSE_ALARM cancel latched for id=%s\n",
          activeAlertDocId.c_str());
    }
  } else {
    if (pressed) {
      const unsigned long heldMs = now - pressStartMs;
      if (!actionLatched && !longPressLatched &&
          heldMs < SOS_FALSE_ALARM_HOLD_MS &&
          !emergencyAlertBusy && !sosPressPending) {
        if (sosSessionActive) {
          actionLatched = true;
          Serial.println(
              "[BUTTON] Short press ignored — SOS already ACTIVE (hold 3s to cancel).");
        } else {
          actionLatched = true;
          sosPressPending = true;
          lastVoiceKeyword = "SOS BUTTON";
          Serial.printf("[BUTTON] Released after %lums — SOS trigger.\n", heldMs);
        }
      } else if (longPressLatched) {
        Serial.println("[BUTTON] Released after FALSE_ALARM hold.");
      } else if (emergencyAlertBusy) {
        Serial.println("[BUTTON] Released during SOS processing.");
      } else {
        Serial.println("[BUTTON] Released.");
      }
    }
    pressed = false;
    actionLatched = false;
    longPressLatched = false;
  }
}

void loop() {
  // Button is sampled here and again inside the voice check.
  // Physical SOS stays independent of the voice one-shot latch.
  serviceSosButtons();
  if ((falseAlarmCancelPending || sosCancelRequested) && !emergencyAlertBusy) {
    falseAlarmCancelPending = false;
    sosCancelRequested = false;
    cancelActiveSosAsFalseAlarm("PHYSICAL_BUTTON_LONG_PRESS");
    return;
  }
  if (sosPressPending) {
    sosPressPending = false;
    triggerEmergencyAlertProcess("sos");
    return;
  }

  // Continuous HELP listening only — never SMS from the classify loop itself.
  // One confirmed HELP → one emergency process; stay locked until cooldown+quiet.
  bool voiceTriggerDetected = checkVoiceHelpTrigger();
  if (voiceTriggerDetected) {
    if (emergencyAlertBusy) {
      Serial.println("[VOICE] Duplicate HELP ignored — alert already processing.");
    } else {
      voiceKeywordCurrentlyActive = true;
      voiceQuietStreak = 0;
      voiceFreshQuietStreak = 0;
      // Armed bit already cleared inside checkVoiceHelpTrigger (one-shot).
      lastVoiceTriggerTime = millis();
      voiceRearmGraceUntilMs = 0;
      voiceFreshUtteranceRequired = true;
      voiceSawQuietSinceArm = false;
      Serial.println("[VOICE] SOS trigger accepted.");
      Serial.println("[VOICE] Voice SOS locked.");
      triggerEmergencyAlertProcess("voice_help");
    }
  } else {
    if (voiceKeywordCurrentlyActive) {
      voiceKeywordCurrentlyActive = false;
    }
    // Re-arm once only after cooldown AND sustained quiet (no force-rearm).
    // Force-rearm was re-enabling detection while ambient audio still looked like HELP.
    if (!voiceDetectorArmed && !voiceKeywordCurrentlyActive && !emergencyAlertBusy) {
      const unsigned long sinceSos = millis() - lastVoiceTriggerTime;
      const bool coolDone = sinceSos > VOICE_COOLDOWN_MS;
      const bool quietDone = voiceQuietStreak >= VOICE_REARM_QUIET_SLICES;
      if (coolDone && quietDone) {
        Serial.println("[VOICE] Quiet period completed.");
        voiceQuietStreak = 0;
        voiceFreshQuietStreak = 0;
        recoverMicrophoneListening();
        Serial.println("[VOICE] Audio buffer cleared.");
        voiceDetectorArmed = true;
        voiceRearmGraceUntilMs = millis() + VOICE_POST_REARM_GRACE_MS;
        voiceFreshUtteranceRequired = true;
        voiceSawQuietSinceArm = false;
        Serial.println("[VOICE] Voice SOS re-armed.");
        Serial.println("[VOICE] Waiting for a fresh HELP.");
      } else if (coolDone && !quietDone) {
        static unsigned long lastQuietWaitLog = 0;
        if (millis() - lastQuietWaitLog > 4000) {
          lastQuietWaitLog = millis();
          Serial.printf("[VOICE] Cooldown done — waiting quiet %u/%u slices before rearm.\n",
                        (unsigned)voiceQuietStreak, (unsigned)VOICE_REARM_QUIET_SLICES);
        }
      }
    }
  }

  serviceSosButtons();
  if ((falseAlarmCancelPending || sosCancelRequested) && !emergencyAlertBusy) {
    falseAlarmCancelPending = false;
    sosCancelRequested = false;
    cancelActiveSosAsFalseAlarm("PHYSICAL_BUTTON_LONG_PRESS");
    return;
  }
  if (pendingFalseAlarmSync && !emergencyAlertBusy) {
    static unsigned long lastFaRetryMs = 0;
    if (millis() - lastFaRetryMs > 15000UL) {
      lastFaRetryMs = millis();
      restoreActiveAlertFromNvs();
      if (activeAlertDocId.length() > 0) {
        bool signaled = signalDeviceFalseAlarmCancel(activeAlertDocId);
        bool patched = patchFalseAlarmToFirestore(activeAlertDocId);
        if (signaled || patched) {
          pendingFalseAlarmSync = false;
          sosSessionActive = false;
          clearActiveAlertFromNvs();
          Serial.printf("[SOS] Pending FALSE_ALARM sync OK id=%s\n",
                        activeAlertDocId.c_str());
          activeAlertDocId = "";
        }
      }
    }
  }
  if (sosPressPending) {
    sosPressPending = false;
    triggerEmergencyAlertProcess("sos");
    return;
  }

  // 3. Process continuous GPS serial stream to maintain exact real-time coordinates
  processGPSStream();

  // 4. SOS contact poll (default 10s) — must claim modem bus from I2S or HTTP 706s.
  //    Never run during an active SOS/SMS transaction.
  static unsigned long lastHeartbeatTime = 0;
  static unsigned long lastLocationSyncTime = 0;
  static unsigned long lastConfigPullTime = 0;
  if (!emergencyAlertBusy &&
      (millis() - lastConfigPullTime > SAFEWALK_CONFIG_POLL_MS ||
       (dynamicParentPhone.length() == 0 && millis() - lastConfigPullTime > 3000UL))) {
    lastConfigPullTime = millis();
    Serial.println("[CONFIG] Checking Firestore configuration...");
    claimModemBusFromI2S("CFGPOLL");
    fetchDeviceConfig(false);
    if (millis() - lastHeartbeatTime > 60000UL) {
      lastHeartbeatTime = millis();
      syncDeviceHeartbeatToFirestore();
    }
    releaseModemBusToI2S();
  } else if (!emergencyAlertBusy && millis() - lastHeartbeatTime > 60000UL) {
    lastHeartbeatTime = millis();
    claimModemBusFromI2S("HEARTBEAT");
    syncDeviceHeartbeatToFirestore();
    releaseModemBusToI2S();
  }
  if (!emergencyAlertBusy && millis() - lastLocationSyncTime > GPS_SYNC_INTERVAL_MS) {
    lastLocationSyncTime = millis();
    double currentLat = 0.0;
    double currentLon = 0.0;
    bool got = false;
    processGPSStream();
    if (globalHasGPSFix && isValidLatLon(globalCurrentLat, globalCurrentLon) &&
        gpsFixAgeMs() < GPS_RECENT_CACHE_MS) {
      currentLat = globalCurrentLat;
      currentLon = globalCurrentLon;
      globalLocationSource = (gpsFixAgeMs() <= GPS_FRESH_MAX_MS) ? "FRESH_GPS" : "last_known";
      got = true;
    }

    // Always claim modem: T-A7670 GNSS is onboard (AT/NMEA on modem UART),
    // not only the optional L76K UART. Skipping this left child GPS frozen.
    claimModemBusFromI2S("LOCSYNC");
    String ping;
    if (!sendATCommand("AT", ping, 1500)) {
      Serial.println("[GPS] Modem not ready after I2S release — skip GPS cycle");
    } else {
      ensureGnssPoweredForSos();
      processModemNmeaStream();
      processGPSStream();
      if (!got && globalHasGPSFix && isValidLatLon(globalCurrentLat, globalCurrentLon) &&
          gpsFixAgeMs() <= GPS_FRESH_MAX_MS) {
        currentLat = globalCurrentLat;
        currentLon = globalCurrentLon;
        globalLocationSource = "FRESH_GPS";
        got = true;
      }
      if (!got && gnssInfoCmdSupport != -1) {
        got = queryA7670InternalGNSS(currentLat, currentLon);
        if (!got) got = queryA7670CGPSINFO(currentLat, currentLon);
        if (got && isValidLatLon(currentLat, currentLon)) {
          globalLocationSource = "FRESH_GPS";
        }
      }
      if (got && isValidLatLon(currentLat, currentLon)) {
        if (syncDeviceCoordinatesToFirestore(currentLat, currentLon)) {
          lastHeartbeatTime = millis();
        }
      } else {
        Serial.println("[GPS] No satellite lock yet — keep sky view, wait for next cycle.");
        if (syncNoGpsFixToFirestore()) {
          lastHeartbeatTime = millis();
        }
      }
    }
    releaseModemBusToI2S();
  }

  // GPS follow-up SMS disabled: guardians get SMS only on HELP/SOS detection,
  // never from a later location refresh in the continuous loop.
  // Firebase-only refresh after SOS is allowed when a better satellite fix arrives.
  if (pendingEmergencySMSCoordinateUpdate && !emergencyAlertBusy) {
    static unsigned long sosRefreshDeadlineMs = 0;
    if (sosRefreshDeadlineMs == 0) {
      sosRefreshDeadlineMs = millis() + 90000UL; // keep seeking a live fix for 90s
    }
    processGPSStream();
    if (globalHasGPSFix && isValidLatLon(globalCurrentLat, globalCurrentLon) &&
        gpsFixAgeMs() <= GPS_FRESH_MAX_MS) {
      claimModemBusFromI2S("SOS_GPS_REFRESH");
      globalLocationSource = "FRESH_GPS";
      syncDeviceCoordinatesToFirestore(globalCurrentLat, globalCurrentLon);
      releaseModemBusToI2S();
      pendingEmergencySMSCoordinateUpdate = false;
      sosRefreshDeadlineMs = 0;
      Serial.println("[GPS] Post-SOS Firebase refresh with fresher satellite fix.");
    } else if (millis() > sosRefreshDeadlineMs) {
      pendingEmergencySMSCoordinateUpdate = false;
      sosRefreshDeadlineMs = 0;
      Serial.println("[GPS] Post-SOS refresh window expired — keeping last SOS coords.");
    }
  }

  // 6. Periodically monitor incoming serial data and SMS notifications (+CMTI) from modem
  checkIncomingModemData();
}

// Discards all pending bytes from the modem UART receive buffer.
// Call this between operations to prevent cross-command response contamination.
void flushModemBuffer() {
  unsigned long t = millis();
  while (millis() - t < 200) {
    while (modemSerial.available()) {
      modemSerial.read();
    }
    delay(20);
  }
}

// Stop I2S clocks on shared DTR/RI pins and wake the A7670 for exclusive AT use.
void claimModemBusFromI2S(const char* reason) {
  Serial.printf("[MODEM] Claiming UART/pins for modem (%s)\n",
                reason != nullptr ? reason : "alert");

  micPaused = true;
  ei_classifier_ready = false;
  modemOwnsSharedPins = true;
  delay(20);

  // Unblock micCaptureTask i2s_read before uninstall — otherwise GPIO25/33
  // stay in I2S mode and outdoor GNSS/HTTP never get AT OK.
  if (i2sDriverInstalled) {
    i2s_stop(I2S_PORT);
    delay(40);
    esp_err_t err = i2s_driver_uninstall(I2S_PORT);
    i2sDriverInstalled = false;
    Serial.printf("[MODEM] I2S stopped for modem access (err=%d)\n", (int)err);
  }

  gpio_reset_pin((gpio_num_t)BOARD_PIN_DTR);
  pinMode(BOARD_PIN_DTR, OUTPUT);
  digitalWrite(BOARD_PIN_DTR, LOW); // keep modem awake

  gpio_reset_pin((gpio_num_t)BOARD_PIN_RI);
  pinMode(BOARD_PIN_RI, INPUT);

  delay(350);
  flushModemBuffer();
  if (!ensureModemResponsive("after reclaiming DTR/RI from I2S")) {
    digitalWrite(BOARD_PIN_DTR, HIGH);
    delay(50);
    digitalWrite(BOARD_PIN_DTR, LOW);
    delay(300);
    flushModemBuffer();
    ensureModemResponsive("GPS/modem second try");
  }
}

void releaseModemBusToI2S() {
  modemOwnsSharedPins = false;
}

bool ensureModemResponsive(const char* reason) {
  String response;
  for (int i = 0; i < 10; i++) {
    if (sendATCommand("AT", response, 1000)) {
      Serial.printf("[MODEM] AT OK (%s) attempt=%d resp=%s\n",
                    reason != nullptr ? reason : "ping", i + 1, response.c_str());
      sendATCommand("ATE0", response, 1000);
      return true;
    }
    Serial.printf("[MODEM] AT timeout/empty (%s) attempt=%d\n",
                  reason != nullptr ? reason : "ping", i + 1);
    // Brief DTR wake pulse then hold LOW
    digitalWrite(BOARD_PIN_DTR, HIGH);
    delay(40);
    digitalWrite(BOARD_PIN_DTR, LOW);
    delay(200);
  }
  Serial.printf("[MODEM] ERROR: modem still unresponsive (%s)\n",
                reason != nullptr ? reason : "ping");
  return false;
}

// Emergency path: wait/recover until SIM is READY (SMS needs this).
bool ensureSimReadyForSms() {
  String response;
  for (int i = 0; i < 12; i++) {
    if (!sendATCommand("AT+CPIN?", response, 1500)) {
      delay(400);
      continue;
    }
    if (response.indexOf("READY") != -1) {
      Serial.println("[SMS][STAGE3] SIM READY for emergency SMS.");
      return true;
    }
    // Hardware: missing/unseated SIM — do not burn 12 retries / CFUN cycles.
    if (response.indexOf("SIM not inserted") != -1 ||
        response.indexOf("SIM NOT INSERTED") != -1) {
      Serial.println("[SMS][STAGE3] FAIL: +CME ERROR: SIM not inserted.");
      Serial.println("[SMS][STAGE3] Reseat the Nano-SIM (gold contacts down), power-cycle,");
      Serial.println("[SMS][STAGE3] then Serial: CFGSYNC then TESTSMS. Software cannot send SMS without SIM.");
      return false;
    }
    if (response.indexOf("SIM failure") != -1 ||
        response.indexOf("SIM FAILURE") != -1) {
      Serial.println("[SMS][STAGE3] FAIL: SIM failure — clean contacts / try another SIM.");
      return false;
    }
    Serial.printf("[SMS][STAGE3] SIM not ready yet (%s) — retry %d/12\n",
                  response.c_str(), i + 1);
    if (i == 4) {
      // Soft radio bounce often clears transient "SIM failure" after I2S/modem bus reclaim.
      Serial.println("[SMS] Soft radio recover AT+CFUN=0 / AT+CFUN=1 ...");
      sendATCommand("AT+CFUN=0", response, 3000);
      delay(1500);
      sendATCommand("AT+CFUN=1", response, 8000);
      delay(2000);
    }
    delay(800);
  }
  Serial.println("[SMS][STAGE3] WARNING: SIM still not READY — SMS may fail. Reseat SIM / check load.");
  return false;
}

// Power onboard A7670 GNSS and wait for READY before any CGNSSINFO/CGPSINFO.
// Do NOT send AT+CGPS=1 here — on A7670E-FASE it is not required and often ERRORs.
// Correct sequence (SIMCom / LilyGO): AT+CGNSSPWR=1 → wait +CGNSSPWR: READY! → query.
void ensureGnssPoweredForSos() {
  if (gnssPowerReady) {
    Serial.println("[GPS] GNSS status: already powered.");
    return;
  }

  String response;
  Serial.println("[GPS] GNSS status: powering (AT+CGNSSPWR=1)...");
  sendATCommand("AT+CGNSSPWR=1", response, 3000);
  Serial.printf("[GPS] AT+CGNSSPWR=1 -> %s\n",
                response.length() ? response.c_str() : "<empty>");

  unsigned long t0 = millis();
  while (millis() - t0 < GNSS_READY_WAIT_MS) {
    // Drain URCs looking for READY
    while (modemSerial.available()) {
      response += (char)modemSerial.read();
    }
    if (response.indexOf("READY") != -1) {
      gnssPowerReady = true;
      Serial.println("[GPS] GNSS status: READY");
      return;
    }
    // Some firmwares expose power state via query instead of URC.
    String q;
    if (sendATCommand("AT+CGNSSPWR?", q, 1000)) {
      // +CGNSSPWR: <GNSS_Power_status>,...  non-zero = on
      if (q.indexOf("+CGNSSPWR:") != -1 && q.indexOf("0,0") == -1) {
        // Still may need a moment; keep waiting unless READY seen.
      }
      response += q;
      if (q.indexOf("READY") != -1 || q.indexOf("+CGNSSPWR: 1") != -1) {
        gnssPowerReady = true;
        Serial.println("[GPS] GNSS status: powered (query).");
        return;
      }
    }
    delay(250);
  }

  // Proceed anyway — queries may still work after OK without URC on some FW.
  Serial.println("[GPS] GNSS status: READY timeout — will still try one query.");
  gnssPowerReady = true;
}

bool ensureAppNetwork(bool forceReopen) {
  String response;
  if (!ensureModemResponsive("before packet data")) {
    return false;
  }

  sendATCommand("AT+CPIN?", response, 2000);
  Serial.printf("[MODEM] Command: AT+CPIN?\n[MODEM] Response: %s\n",
                response.length() ? response.c_str() : "<empty/timeout>");
  if (response.indexOf("READY") == -1) {
    Serial.println("[MODEM] SIM not READY — skipping HTTP/data.");
    return false;
  }

  bool registered = false;
  sendATCommand("AT+CREG?", response, 2000);
  Serial.printf("[MODEM] Command: AT+CREG?\n[MODEM] Response: %s\n",
                response.length() ? response.c_str() : "<empty/timeout>");
  if (response.indexOf(",1") != -1 || response.indexOf(",5") != -1) registered = true;
  sendATCommand("AT+CEREG?", response, 2000);
  Serial.printf("[MODEM] Command: AT+CEREG?\n[MODEM] Response: %s\n",
                response.length() ? response.c_str() : "<empty/timeout>");
  if (response.indexOf(",1") != -1 || response.indexOf(",5") != -1) registered = true;
  sendATCommand("AT+CGREG?", response, 2000);
  if (response.indexOf(",1") != -1 || response.indexOf(",5") != -1) registered = true;
  if (!registered) {
    Serial.println("[MODEM] Not registered on cellular network — skipping HTTP/data.");
    return false;
  }

  if (forceReopen) {
    Serial.println("[NETWORK] Forcing PDP reopen (HTTP/TLS recover)...");
    sendATCommand("AT+HTTPTERM", response, 2000);
    delay(150);
    sendATCommand("AT+CNACT=1,0", response, 5000);
    sendATCommand("AT+NETCLOSE", response, 5000);
    delay(700);
  } else {
    // Already active with a real IP?
    sendATCommand("AT+CNACT?", response, 2000);
    if (response.indexOf(",1") != -1 || response.indexOf("\"") != -1) {
      // Active context often shows +CNACT: 1,1,"x.x.x.x"
      if (response.indexOf("0.0.0.0") == -1 && response.indexOf(",1") != -1) {
        Serial.println("[NETWORK] App network already active (CNACT).");
        return true;
      }
    }
    sendATCommand("AT+NETOPEN?", response, 2000);
    if (response.indexOf("+NETOPEN: 1") != -1 || response.indexOf(",1") != -1) {
      Serial.println("[NETWORK] App network already active (NETOPEN).");
      return true;
    }
  }

  String setAPNCommand = "AT+CGDCONT=1,\"IP\",\"" + activeAPN + "\"";
  sendATCommand(setAPNCommand, response, 3000);

  sendATCommand("AT+CNACT=1,1", response, 8000);
  Serial.printf("[MODEM] Command: AT+CNACT=1,1\n[MODEM] Response: %s\n",
                response.length() ? response.c_str() : "<empty/timeout>");
  if (response.indexOf("OK") != -1 || response.indexOf("ACTIVE") != -1) {
    return true;
  }

  sendATCommand("AT+NETOPEN", response, 8000);
  Serial.printf("[MODEM] Command: AT+NETOPEN\n[MODEM] Response: %s\n",
                response.length() ? response.c_str() : "<empty/timeout>");
  if (response.indexOf("OK") != -1 || response.indexOf("already") != -1 ||
      response.indexOf("Already") != -1) {
    return true;
  }

  Serial.println("[NETWORK] Failed to activate packet data for HTTP.");
  return false;
}

// Tear down HTTP + PDP after SIMCom HTTPS failures (715 network/SSL is common).
bool recoverAppNetworkForHttps(int httpCodeHint) {
  Serial.printf("[NETWORK] HTTPS recover after HTTP code=%d\n", httpCodeHint);
  String response;
  flushModemBuffer();
  sendATCommand("AT+HTTPTERM", response, 2000);
  delay(200);
  // Prefer TLS1.2 on recover — some A7670 builds stall on sslversion=4 after 715.
  sendATCommand("AT+CSSLCFG=\"sslversion\",0,3", response, 2000);
  sendATCommand("AT+CSSLCFG=\"authmode\",0,0", response, 2000);
  sendATCommand("AT+CSSLCFG=\"ignorelocaltime\",0,1", response, 2000);
  sendATCommand("AT+CSSLCFG=\"enableSNI\",0,1", response, 2000);
  return ensureAppNetwork(true);
}

// Initialise board power rails and boot up module
void initializeA7670() {
  Serial.println("[MODEM] Initializing hardware control lines...");

  // Configure pins
  pinMode(BOARD_POWERON, OUTPUT);
  pinMode(BOARD_PWRKEY, OUTPUT);
  pinMode(BOARD_RESET, OUTPUT);
  pinMode(BOARD_PIN_DTR, OUTPUT);
  pinMode(BOARD_PIN_RI, INPUT);

  // 1. Turn on the power regulator/LDO to the cellular modem
  digitalWrite(BOARD_POWERON, HIGH);
  delay(500); // Give the regulator time to stabilize voltage

  // 2. Release reset pin (keep high)
  digitalWrite(BOARD_RESET, HIGH);

  // 3. Hold DTR low so the modem stays awake through startup.
  //    GPIO 25 is then handed to the INMP441 word-select in initI2SMicrophone().
  digitalWrite(BOARD_PIN_DTR, LOW);

  Serial.println("[MODEM] Checking modem communication...");
  String response;
  bool isResponsive = false;

  // Try pinging modem with wake-up CR/LF
  for (int i = 0; i < 3; i++) {
    modemSerial.println("AT");
    delay(200);
    if (sendATCommand("AT", response, 1000)) {
      isResponsive = true;
      break;
    }
  }

  if (!isResponsive) {
    Serial.println("[MODEM] Modem unresponsive. Pulsing PWRKEY to power on...");
    
    // Pulse PWRKEY HIGH for 1.5s to trigger power on
    digitalWrite(BOARD_PWRKEY, HIGH);
    delay(1500);
    digitalWrite(BOARD_PWRKEY, LOW);
    
    // Wait for boot sequence
    Serial.println("[MODEM] Waiting for boot...");
    delay(6000);
    
    // Check communication
    int retries = 10;
    while (retries > 0) {
      if (sendATCommand("AT", response, 1000)) {
        isResponsive = true;
        Serial.println("[MODEM] Modem is online and responding to AT commands.");
        break;
      }
      delay(1000);
      retries--;
    }
    
    // If still unresponsive, perform a full hardware RESET
    if (!isResponsive) {
      Serial.println("[MODEM] Still unresponsive. Triggering hardware RESET pulse...");
      digitalWrite(BOARD_RESET, LOW);
      delay(300);
      digitalWrite(BOARD_RESET, HIGH);
      delay(5000);

      // Pulse PWRKEY after reset
      digitalWrite(BOARD_PWRKEY, HIGH);
      delay(1500);
      digitalWrite(BOARD_PWRKEY, LOW);
      delay(6000);

      for (int r = 0; r < 10; r++) {
        if (sendATCommand("AT", response, 1000)) {
          isResponsive = true;
          Serial.println("[MODEM] Modem recovered after hardware reset!");
          break;
        }
        delay(1000);
      }
    }
  } else {
    Serial.println("[MODEM] Modem is already powered on.");
  }

  // Turn off local echo for cleaner responses
  sendATCommand("ATE0", response);
  
  // Wait up to 15 seconds for SIM card to become READY
  int simRetries = 15;
  bool simReady = false;
  while (simRetries > 0) {
    sendATCommand("AT+CPIN?", response);
    Serial.printf("[MODEM] Checking SIM status: %s\n", response.c_str());
    if (response.indexOf("READY") != -1) {
      simReady = true;
      break;
    }
    delay(1000);
    simRetries--;
  }

  if (!simReady) {
    Serial.println("[MODEM] WARNING: SIM card not ready or requires PIN!");
  } else {
    Serial.println("[MODEM] SIM card status verification complete: READY.");
  }

  // --- SSL CONFIG DEBUG ---
  String debugResp;
  Serial.println("--- SSL CONFIG DEBUG ---");
  sendATCommand("AT+CSSLCFG=?", debugResp, 3000);
  Serial.println("AT+CSSLCFG=? -> " + debugResp);
  
  sendATCommand("AT+CSSLCFG=\"sslversion\",0,4", debugResp, 3000);
  Serial.println("sslversion -> " + debugResp);
  
  sendATCommand("AT+CSSLCFG=\"authmode\",0,0", debugResp, 3000);
  Serial.println("authmode -> " + debugResp);
  
  sendATCommand("AT+CSSLCFG=\"ignorelocaltime\",0,1", debugResp, 3000);
  Serial.println("ignorelocaltime -> " + debugResp);
  
  sendATCommand("AT+CSSLCFG=\"enableSNI\",0,1", debugResp, 3000);
  Serial.println("enableSNI -> " + debugResp);
  Serial.println("------------------------");
}

// Helper to send AT command and capture response (single-flight via mutex).
bool sendATCommand(const String& cmd, String& response, unsigned long timeout) {
  if (modemAtMutex != nullptr) {
    xSemaphoreTake(modemAtMutex, portMAX_DELAY);
  }

  response = "";
  while (modemSerial.available()) {
    modemSerial.read();
  }

  modemSerial.println(cmd);
  modemSerial.flush();

  unsigned long start = millis();
  bool sawTerminal = false;
  while (millis() - start < timeout) {
    while (modemSerial.available()) {
      char c = modemSerial.read();
      response += c;
    }
    // Accept common A7670 terminators (with or without CR).
    if (response.indexOf("OK") != -1 ||
        response.indexOf("ERROR") != -1 ||
        response.indexOf("+CME ERROR") != -1 ||
        response.indexOf("+CMS ERROR") != -1) {
      // Give a few ms for trailing characters after OK/ERROR.
      delay(15);
      while (modemSerial.available()) {
        char c = modemSerial.read();
        response += c;
      }
      sawTerminal = true;
      break;
    }
    delay(2);
  }

  response.trim();
  const bool empty = (response.length() == 0);
  const bool hasError =
      (response.indexOf("+CME ERROR") != -1) ||
      (response.indexOf("+CMS ERROR") != -1) ||
      (response.indexOf("ERROR") != -1 && response.indexOf("OK") == -1);
  const bool ok = (!empty && response.indexOf("OK") != -1 && !hasError);

  if (!ok) {
    Serial.printf("[MODEM] Command: %s\n", cmd.c_str());
    if (empty) {
      Serial.printf("[MODEM] Response: <empty/timeout after %lu ms>\n", timeout);
      Serial.println("[MODEM] Reason: no UART data (modem busy, asleep, or I2S still holding DTR/RI)");
    } else if (hasError) {
      Serial.printf("[MODEM] Response: %s\n", response.c_str());
      Serial.println("[MODEM] Reason: modem returned ERROR");
    } else if (!sawTerminal) {
      Serial.printf("[MODEM] Response: %s\n", response.c_str());
      Serial.printf("[MODEM] Reason: timeout (%lu ms) without OK/ERROR\n", timeout);
    } else {
      Serial.printf("[MODEM] Response: %s\n", response.c_str());
    }
  }

  if (modemAtMutex != nullptr) {
    xSemaphoreGive(modemAtMutex);
  }
  return ok;
}

// Helper function to extract comma-separated values from NMEA strings
String getField(const String& data, char separator, int index) {
  int found = 0;
  int strIndex[] = { 0, -1 };
  int maxIndex = data.length() - 1;

  for (int i = 0; i <= maxIndex && found <= index; i++) {
    if (data.charAt(i) == separator || i == maxIndex) {
      found++;
      strIndex[0] = strIndex[1] + 1;
      strIndex[1] = (i == maxIndex) ? i + 1 : i;
    }
  }
  return found > index ? data.substring(strIndex[0], strIndex[1]) : "";
}

// Configures external L76K UART (if present) + powers A7670 onboard GNSS correctly.
bool setupGPS() {
  Serial.println("[GPS] Initializing GPS systems...");

  // 1. External Quectel L76K (GPS board variants) on RX: GPIO 22, TX: GPIO 21
  gpsSerial.begin(9600, SERIAL_8N1, BOARD_GPS_RX_PIN, BOARD_GPS_TX_PIN);

  // 2. Onboard A7670 GNSS — power only; wait READY; skip unsupported AT+CGPS=1.
  String resp;
  Serial.println("[GPS] Powering onboard GNSS (AT+CGNSSPWR=1)...");
  sendATCommand("AT+CGNSSPWR=1", resp, 3000);
  Serial.println("[GPS] AT+CGNSSPWR response: " + resp);

  unsigned long t0 = millis();
  while (millis() - t0 < GNSS_READY_WAIT_MS) {
    while (modemSerial.available()) resp += (char)modemSerial.read();
    if (resp.indexOf("READY") != -1) {
      gnssPowerReady = true;
      break;
    }
    delay(200);
  }
  if (!gnssPowerReady) {
    Serial.println("[GPS] GNSS READY URC not seen at boot (will retry on SOS).");
  } else {
    Serial.println("[GPS] GNSS READY at boot.");
  }

  // Optional mode / NMEA port switch — ignore ERROR on SKUs without GNSS.
  sendATCommand("AT+CGNSSMODE=3", resp, 2000);
  sendATCommand("AT+CGNSSPORTSWITCH=1,1", resp, 2000);
  sendATCommand("AT+CGPSHOT", resp, 2000);  // hot-start if almanac present; ERROR is OK

  Serial.println("[GPS] External UART + onboard GNSS init done.");
  return true;
}

bool isValidLatLon(double lat, double lon) {
  if (isnan(lat) || isnan(lon)) return false;
  if (lat < -90.0 || lat > 90.0) return false;
  if (lon < -180.0 || lon > 180.0) return false;
  if (lat == 0.0 && lon == 0.0) return false;
  // Reject known placeholder Manila default sometimes used in demos.
  if (fabs(lat - 14.5995) < 0.005 && fabs(lon - 120.9842) < 0.005) return false;
  // Safewalk trackers run in the PH — drop NMEA mis-parses like 0.14,1.39
  // (decimal degrees wrongly converted as DDMM).
  if (lat < 4.0 || lat > 21.5 || lon < 116.0 || lon > 127.5) return false;
  return true;
}

// A7670 may return NMEA DDMM.MMMM or already-decimal degrees. Wrongly applying
// DDMM to decimal PH coords yields Atlantic junk (~0.14, ~1.39).
bool convertModemLatLon(double rawLat, const String& ns, double rawLon, const String& ew,
                        double& outLat, double& outLon) {
  double lat = 0.0;
  double lon = 0.0;
  if (rawLat >= 4.0 && rawLat <= 21.5 && rawLon >= 116.0 && rawLon <= 127.5) {
    lat = rawLat;
    lon = rawLon;
  } else {
    int latDeg = (int)(rawLat / 100.0);
    double latMin = rawLat - (latDeg * 100.0);
    int lonDeg = (int)(rawLon / 100.0);
    double lonMin = rawLon - (lonDeg * 100.0);
    if (latMin < 0.0 || latMin >= 60.0 || lonMin < 0.0 || lonMin >= 60.0) {
      return false;
    }
    lat = latDeg + (latMin / 60.0);
    lon = lonDeg + (lonMin / 60.0);
  }
  if (ns == "S" || ns == "s") lat = -lat;
  if (ew == "W" || ew == "w") lon = -lon;
  if (!isValidLatLon(lat, lon)) return false;
  outLat = lat;
  outLon = lon;
  return true;
}

unsigned long gpsFixAgeMs() {
  if (!globalHasGPSFix || globalLastFixTime == 0) return ULONG_MAX;
  return millis() - globalLastFixTime;
}

unsigned long lbsFixAgeMs() {
  if (globalLastLbsTime == 0 || !isValidLatLon(globalLbsLat, globalLbsLon)) return ULONG_MAX;
  return millis() - globalLastLbsTime;
}

bool storeSatelliteFix(double lat, double lon, const char* via) {
  if (!isValidLatLon(lat, lon)) return false;
  globalCurrentLat = lat;
  globalCurrentLon = lon;
  globalHasGPSFix = true;
  globalLastFixTime = millis();
  globalLocationSource = "FRESH_GPS";
  Serial.printf("[GPS] Fresh GPS fix acquired via %s: %.6f, %.6f\n",
                via != nullptr ? via : "?", lat, lon);
  Serial.println("[GPS] Coordinates validated.");
  return true;
}

// Parses standard NMEA sentences ($GNGGA, $GPGGA, $GNRMC, $GPRMC) to extract exact lat/lon
void parseNMEASentence(const String& sentence) {
  const bool gga = sentence.indexOf("GGA") == 3;  // $xxGGA
  const bool rmc = sentence.indexOf("RMC") == 3;
  // 1. Check GGA sentence for 3D fix
  if (gga) {
    String fixStr = getField(sentence, ',', 6);
    int fix = fixStr.toInt();
    if (fix > 0) {
      String latStr = getField(sentence, ',', 2);
      String latNS  = getField(sentence, ',', 3);
      String lonStr = getField(sentence, ',', 4);
      String lonEW  = getField(sentence, ',', 5);

      if (latStr.length() > 0 && lonStr.length() > 0) {
        double calcLat = 0.0;
        double calcLon = 0.0;
        if (convertModemLatLon(latStr.toDouble(), latNS, lonStr.toDouble(), lonEW,
                               calcLat, calcLon)) {
          storeSatelliteFix(calcLat, calcLon, "NMEA-GGA");
        }
      }
    }
  } else if (rmc) {
    String status = getField(sentence, ',', 2);
    if (status == "A") { // 'A' = Active / Valid fix
      String latStr = getField(sentence, ',', 3);
      String latNS  = getField(sentence, ',', 4);
      String lonStr = getField(sentence, ',', 5);
      String lonEW  = getField(sentence, ',', 6);

      if (latStr.length() > 0 && lonStr.length() > 0) {
        double calcLat = 0.0;
        double calcLon = 0.0;
        if (convertModemLatLon(latStr.toDouble(), latNS, lonStr.toDouble(), lonEW,
                               calcLat, calcLon)) {
          storeSatelliteFix(calcLat, calcLon, "NMEA-RMC");
        }
      }
    }
  }
}

bool isNmeaFixSentence(const String& sentence) {
  return sentence.startsWith("$GNGGA") || sentence.startsWith("$GPGGA") ||
         sentence.startsWith("$GLGGA") || sentence.startsWith("$GBGGA") ||
         sentence.startsWith("$GAGGA") ||
         sentence.startsWith("$GNRMC") || sentence.startsWith("$GPRMC") ||
         sentence.startsWith("$GLRMC") || sentence.startsWith("$GBRMC");
}

// Continuously reads and buffers NMEA data from the GPS UART
void processGPSStream() {
  while (gpsSerial.available()) {
    char c = gpsSerial.read();
    if (c == '\n') {
      gpsNmeaLineBuffer.trim();
      if (gpsNmeaLineBuffer.length() > 0 && isNmeaFixSentence(gpsNmeaLineBuffer)) {
        parseNMEASentence(gpsNmeaLineBuffer);
      }
      gpsNmeaLineBuffer = "";
    } else if (c != '\r') {
      if (gpsNmeaLineBuffer.length() < 128) {
        gpsNmeaLineBuffer += c;
      }
    }
  }
}

// T-A7670 onboard GNSS NMEA often arrives on the modem UART after PORTSWITCH.
// Call only while the modem bus is claimed (not during AT command wait).
void processModemNmeaStream() {
  static String modemNmeaLineBuffer = "";
  unsigned long t0 = millis();
  while (modemSerial.available() && (millis() - t0) < 400) {
    char c = (char)modemSerial.read();
    if (c == '\n') {
      modemNmeaLineBuffer.trim();
      if (modemNmeaLineBuffer.length() > 0 && isNmeaFixSentence(modemNmeaLineBuffer)) {
        parseNMEASentence(modemNmeaLineBuffer);
      }
      modemNmeaLineBuffer = "";
    } else if (c != '\r') {
      if (modemNmeaLineBuffer.length() < 128) {
        modemNmeaLineBuffer += c;
      }
    }
  }
}

// Queries A7670 internal GNSS engine via AT+CGNSSINFO
// Official format: +CGNSSINFO: <mode>,<GPS_SVs>,<GLONASS>,<BEIDOU>,<lat>,N/S,<lon>,E/W,...
bool queryA7670InternalGNSS(double& lat, double& lon) {
  if (gnssInfoCmdSupport == 2 || gnssInfoCmdSupport == -1) return false;

  String resp;
  if (!sendATCommand("AT+CGNSSINFO", resp, 2500)) {
    if (resp.indexOf("ERROR") != -1) {
      static uint8_t errCount = 0;
      if (++errCount >= 2) {
        Serial.println("[GPS] AT+CGNSSINFO unsupported/ERROR — will prefer CGPSINFO.");
        if (gnssInfoCmdSupport == 0) gnssInfoCmdSupport = 2; // try CGPS next
      }
    }
    return false;
  }
  int idx = resp.indexOf("+CGNSSINFO:");
  if (idx == -1) {
    if (resp.indexOf("ERROR") != -1) {
      if (gnssInfoCmdSupport == 0) gnssInfoCmdSupport = 2;
    }
    return false;
  }
  gnssInfoCmdSupport = 1;
  String line = resp.substring(idx);
  int endL = line.indexOf("\n");
  if (endL != -1) line = line.substring(0, endL);
  line.trim();

  // Empty fields = powered but no fix yet (not a command failure).
  String mode = getField(line, ',', 1);
  if (mode.length() == 0 || line.indexOf(",,,,") != -1) {
    static unsigned long lastSatLog = 0;
    if (millis() - lastSatLog > 10000) {
      lastSatLog = millis();
      Serial.println("[GPS] Waiting for valid fix... (CGNSSINFO empty)");
    }
    return false;
  }

  // mode 2/3 = 2D/3D fix per SIMCom note
  int modeVal = mode.toInt();
  if (modeVal > 0 && modeVal < 2) {
    return false;
  }

  // Search offsets 1..6 so lat/NS/lon/EW at field 5 is found.
  for (int offset = 1; offset <= 6; offset++) {
    String pLat = getField(line, ',', offset);
    String pNS  = getField(line, ',', offset + 1);
    String pLon = getField(line, ',', offset + 2);
    String pEW  = getField(line, ',', offset + 3);

    if ((pNS == "N" || pNS == "S") && (pEW == "E" || pEW == "W") &&
        pLat.length() >= 4 && pLon.length() >= 4) {
      if (convertModemLatLon(pLat.toDouble(), pNS, pLon.toDouble(), pEW, lat, lon) &&
          storeSatelliteFix(lat, lon, "CGNSSINFO")) {
        return true;
      }
      // Invalid parse — do not overwrite a good cache.
      return false;
    }
  }
  return false;
}

// Queries A7670 GPS engine via AT+CGPSINFO
bool queryA7670CGPSINFO(double& lat, double& lon) {
  if (gnssInfoCmdSupport == 1 || gnssInfoCmdSupport == -1) return false;

  String resp;
  if (!sendATCommand("AT+CGPSINFO", resp, 2500)) {
    if (resp.indexOf("ERROR") != -1) {
      static uint8_t errCount = 0;
      if (++errCount >= 2) {
        Serial.println("[GPS] AT+CGPSINFO unsupported/ERROR — stop repeating.");
        gnssInfoCmdSupport = (gnssInfoCmdSupport == 0) ? -1 : gnssInfoCmdSupport;
      }
    }
    return false;
  }
  int idx = resp.indexOf("+CGPSINFO:");
  if (idx == -1) {
    if (resp.indexOf("ERROR") != -1 && gnssInfoCmdSupport == 0) gnssInfoCmdSupport = -1;
    return false;
  }
  if (gnssInfoCmdSupport == 0) gnssInfoCmdSupport = 2;

  String line = resp.substring(idx);
  int endL = line.indexOf("\n");
  if (endL != -1) line = line.substring(0, endL);
  line.trim();

  String latStr = getField(line, ',', 1);
  String latNS  = getField(line, ',', 2);
  String lonStr = getField(line, ',', 3);
  String lonEW  = getField(line, ',', 4);

  if (latStr.length() == 0 || lonStr.length() == 0) {
    return false; // powered, no fix
  }

  if ((latNS == "N" || latNS == "S") && (lonEW == "E" || lonEW == "W") &&
      latStr.length() >= 4 && lonStr.length() >= 4) {
    if (convertModemLatLon(latStr.toDouble(), latNS, lonStr.toDouble(), lonEW, lat, lon) &&
        storeSatelliteFix(lat, lon, "CGPSINFO")) {
      return true;
    }
  }
  return false;
}

// Queries A7670 cellular base station location (works indoors when satellites are blocked)
bool queryA7670CellularLBS(double& lat, double& lon) {
  Serial.println("[LBS] Querying A7670 cellular base station location (AT+CLBS=1,1)...");

  // Clear pending characters from serial buffer
  while (modemSerial.available()) modemSerial.read();

  // Send AT+CLBS=1,1 to query location from network
  modemSerial.println("AT+CLBS=1,1");

  unsigned long start = millis();
  String lbsResponse = "";
  // Emergency budget: keep LBS under ~3.5s (no long fallback chain).
  while (millis() - start < 3500) {
    while (modemSerial.available()) {
      char c = modemSerial.read();
      lbsResponse += c;
    }
    if (lbsResponse.indexOf("+CLBS:") != -1 && lbsResponse.indexOf("\n", lbsResponse.indexOf("+CLBS:")) != -1) {
      break;
    }
    if (lbsResponse.indexOf("ERROR") != -1 && lbsResponse.indexOf("+CLBS:") == -1) {
      break;
    }
    delay(25);
  }

  Serial.println("[LBS] Raw modem response: " + lbsResponse);

  int idx = lbsResponse.indexOf("+CLBS: 0");
  if (idx != -1) {
    String line = lbsResponse.substring(idx);
    int endL = line.indexOf("\n");
    if (endL != -1) line = line.substring(0, endL);
    line.trim();

    String f1 = getField(line, ',', 1);
    String f2 = getField(line, ',', 2);
    double val1 = f1.toDouble();
    double val2 = f2.toDouble();

    double cLat = 0.0, cLon = 0.0;
    // Auto-detect lat/lon order — PH bounds only (never accept Atlantic junk).
    if (val1 >= 4.0 && val1 <= 22.0 && val2 >= 115.0 && val2 <= 130.0) {
      cLat = val1;
      cLon = val2;
    } else if (val2 >= 4.0 && val2 <= 22.0 && val1 >= 115.0 && val1 <= 130.0) {
      cLat = val2;
      cLon = val1;
    }

    if (isValidLatLon(cLat, cLon)) {
      lat = cLat;
      lon = cLon;
      globalLbsLat = cLat;
      globalLbsLon = cLon;
      globalLastLbsTime = millis();
      // Never mark LBS as a satellite GPS fix.
      Serial.printf("[LBS] Approximate tower location: Lat: %.6f, Lon: %.6f\n", lat, lon);
      return true;
    }
  } else {
    int errIdx = lbsResponse.indexOf("+CLBS:");
    if (errIdx != -1) {
      Serial.printf("[LBS] Cellular location service returned error: %s\n", lbsResponse.substring(errIdx).c_str());
    }
  }
  return false;
}

// Lightweight Online heartbeat — updates lastSeen without needing GPS.
void loadSosCacheFromNvs() {
  if (!sosPrefs.begin("sos", true)) {
    Serial.println("[CONFIG] NVS SOS cache: open failed (read).");
    return;
  }
  dynamicParentPhone = sosPrefs.getString("primary", "");
  dynamicGuardianPhonesCsv = sosPrefs.getString("csv", "");
  dynamicParentUid = sosPrefs.getString("parentUid", "");
  dynamicConfigVersion = sosPrefs.getLong("cfgVer", 0);
  activeAlertDocId = sosPrefs.getString("alertId", "");
  sosSessionActive =
      sosPrefs.getBool("alertOn", false) && activeAlertDocId.length() > 0;
  sosPrefs.end();
  Serial.printf("[CONFIG] NVS SOS cache: primary=%s csv=%s v=%ld\n",
                dynamicParentPhone.length() ? maskPhoneForLog(dynamicParentPhone).c_str() : "(empty)",
                dynamicGuardianPhonesCsv.length() ? "(set)" : "(empty)",
                dynamicConfigVersion);
  if (sosSessionActive) {
    Serial.printf("[CONFIG] Restored ACTIVE alert id=%s (hold 3s = false alarm)\n",
                  activeAlertDocId.c_str());
  }
}

void saveSosCacheToNvs() {
  if (!sosPrefs.begin("sos", false)) {
    Serial.println("[CONFIG] NVS SOS cache: open failed (write).");
    return;
  }
  sosPrefs.putString("primary", dynamicParentPhone);
  sosPrefs.putString("csv", dynamicGuardianPhonesCsv);
  sosPrefs.putString("parentUid", dynamicParentUid);
  sosPrefs.putLong("cfgVer", dynamicConfigVersion);
  sosPrefs.end();
  Serial.println("[CONFIG] SOS recipients saved to NVS for offline button SOS.");
}

void saveActiveAlertToNvs() {
  if (activeAlertDocId.length() == 0) return;
  if (!sosPrefs.begin("sos", false)) return;
  sosPrefs.putString("alertId", activeAlertDocId);
  sosPrefs.putBool("alertOn", true);
  sosPrefs.end();
  Serial.printf("[NVS] Saved ACTIVE alert id=%s\n", activeAlertDocId.c_str());
}

void clearActiveAlertFromNvs() {
  if (!sosPrefs.begin("sos", false)) return;
  sosPrefs.putString("alertId", "");
  sosPrefs.putBool("alertOn", false);
  sosPrefs.end();
}

void restoreActiveAlertFromNvs() {
  if (activeAlertDocId.length() > 0 && sosSessionActive) return;
  if (!sosPrefs.begin("sos", true)) return;
  String id = sosPrefs.getString("alertId", "");
  bool on = sosPrefs.getBool("alertOn", false);
  sosPrefs.end();
  if (on && id.length() > 0) {
    activeAlertDocId = id;
    sosSessionActive = true;
    Serial.printf("[NVS] Restored ACTIVE alert id=%s for cancel\n",
                  activeAlertDocId.c_str());
  }
}

// Parent app listens to devices/{id} — more reliable than emergency_alerts PATCH alone.
bool signalDeviceFalseAlarmCancel(const String& docId) {
  if (docId.length() == 0) return false;
  Serial.printf("[FIREBASE] Signaling cancel on devices/%s alertId=%s\n",
                DEVICE_ID, docId.c_str());
  String response;
  flushModemBuffer();
  if (!ensureAppNetwork()) {
    Serial.println("[FIREBASE] No packet data for device cancel signal.");
  }

  String rfcTimestamp = getNetworkTimeRFC3339();
  String jsonBody = "{\"fields\":{";
  jsonBody += "\"cancelEmergencyAlertId\":{\"stringValue\":\"" + docId + "\"},";
  jsonBody += "\"activeEmergencyAlertId\":{\"stringValue\":\"" + docId + "\"},";
  jsonBody += "\"sosAlertActive\":{\"booleanValue\":false},";
  jsonBody += "\"falseAlarmCancelAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
  jsonBody += "\"falseAlarmCancelNonce\":{\"integerValue\":\"" + String(millis()) + "\"},";
  jsonBody += "\"updatedAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"}";
  jsonBody += "}}";

  String url = "https://firestore.googleapis.com/v1/projects/";
  url += FIREBASE_PROJECT_ID;
  url += "/databases/%28default%29/documents/devices/";
  url += DEVICE_ID;
  url += "?updateMask.fieldPaths=cancelEmergencyAlertId";
  url += "&updateMask.fieldPaths=activeEmergencyAlertId";
  url += "&updateMask.fieldPaths=sosAlertActive";
  url += "&updateMask.fieldPaths=falseAlarmCancelAt";
  url += "&updateMask.fieldPaths=falseAlarmCancelNonce";
  url += "&updateMask.fieldPaths=updatedAt&key=";
  url += FIREBASE_API_KEY;

  sendATCommand("AT+HTTPTERM", response, 2000);
  delay(200);
  sendATCommand("AT+CSSLCFG=\"authmode\",0,0", response, 2000);
  sendATCommand("AT+CSSLCFG=\"sslversion\",0,4", response, 2000);
  sendATCommand("AT+CSSLCFG=\"ignorelocaltime\",0,1", response, 2000);
  sendATCommand("AT+CSSLCFG=\"enableSNI\",0,1", response, 2000);
  if (!sendATCommand("AT+HTTPINIT", response, 4000)) return false;
  sendATCommand("AT+HTTPSSL=1", response, 2000);
  if (!sendATCommand("AT+HTTPPARA=\"CID\",1", response, 2000)) {
    sendATCommand("AT+HTTPPARA=\"CID\",0", response, 2000);
  }
  sendATCommand("AT+HTTPPARA=\"SSLCFG\",0", response, 2000);
  sendATCommand("AT+HTTPPARA=\"URL\",\"" + url + "\"", response, 2000);
  sendATCommand("AT+HTTPPARA=\"CONTENT\",\"application/json\"", response, 2000);
  modemSerial.println("AT+HTTPDATA=" + String(jsonBody.length()) + ",10000");
  delay(200);
  modemSerial.print(jsonBody);
  delay(400);
  modemSerial.println("AT+HTTPACTION=5");
  int httpCode = -1;
  int dataLen = 0;
  bool got = waitHttpActionResult(5, httpCode, dataLen, 25000UL);
  sendATCommand("AT+HTTPTERM", response, 2000);
  if (!got || (httpCode != 200 && httpCode != 201)) {
    Serial.printf("[FIREBASE] Device cancel signal failed (code=%d)\n", httpCode);
    return false;
  }
  Serial.println("[FIREBASE] Device cancel signal OK — parent app can apply FALSE_ALARM.");
  return true;
}

bool syncDeviceHeartbeatToFirestore() {
  Serial.println("[DEVICE SYNC] Heartbeat lastSeen → Firestore");
  String response;
  flushModemBuffer();

  String rfcTimestamp = getNetworkTimeRFC3339();
  String jsonBody = "{\"fields\":{";
  jsonBody += "\"status\":{\"stringValue\":\"active\"},";
  jsonBody += "\"lastSeen\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
  jsonBody += "\"updatedAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"}";
  jsonBody += "}}";

  String url = "https://firestore.googleapis.com/v1/projects/";
  url += FIREBASE_PROJECT_ID;
  // Percent-encode (default) — raw parentheses break AT+HTTPPARA on A7670.
  url += "/databases/%28default%29/documents/devices/";
  url += DEVICE_ID;
  url += "?updateMask.fieldPaths=status&updateMask.fieldPaths=lastSeen&updateMask.fieldPaths=updatedAt&key=";
  url += FIREBASE_API_KEY;

  sendATCommand("AT+HTTPTERM", response, 2000);
  delay(200);
  sendATCommand("AT+CSSLCFG=\"authmode\",0,0", response, 2000);
  sendATCommand("AT+CSSLCFG=\"sslversion\",0,4", response, 2000);
  sendATCommand("AT+CSSLCFG=\"ignorelocaltime\",0,1", response, 2000);
  sendATCommand("AT+CSSLCFG=\"enableSNI\",0,1", response, 2000);

  if (!sendATCommand("AT+HTTPINIT", response, 4000)) return false;
  sendATCommand("AT+HTTPSSL=1", response, 2000);
  // CID optional — ERROR is common with NETOPEN.
  if (!sendATCommand("AT+HTTPPARA=\"CID\",1", response, 2000)) {
    sendATCommand("AT+HTTPPARA=\"CID\",0", response, 2000);
  }
  sendATCommand("AT+HTTPPARA=\"SSLCFG\",0", response, 2000);
  sendATCommand("AT+HTTPPARA=\"URL\",\"" + url + "\"", response, 2000);
  sendATCommand("AT+HTTPPARA=\"CONTENT\",\"application/json\"", response, 2000);

  modemSerial.println("AT+HTTPDATA=" + String(jsonBody.length()) + ",10000");
  delay(200);
  modemSerial.print(jsonBody);
  delay(500);
  // A7670: 5 = PATCH (2 is HEAD).
  modemSerial.println("AT+HTTPACTION=5");
  delay(2000);
  sendATCommand("AT+HTTPTERM", response, 2000);
  return true;
}

// Wait for +HTTPACTION: <method>,<status>,<datalen>
bool waitHttpActionResult(int expectedMethod, int& httpCode, int& dataLen,
                          unsigned long timeoutMs) {
  httpCode = -1;
  dataLen = 0;
  String atResp = "";
  unsigned long start = millis();
  while (millis() - start < timeoutMs) {
    // Keep sampling SOS button so a 3s hold during HTTP can latch cancel.
    serviceSosButtons();
    while (modemSerial.available()) {
      atResp += (char)modemSerial.read();
    }
    int actionIdx = atResp.indexOf("+HTTPACTION:");
    if (actionIdx != -1) {
      int comma1 = atResp.indexOf(",", actionIdx);
      int comma2 = (comma1 == -1) ? -1 : atResp.indexOf(",", comma1 + 1);
      if (comma1 != -1 && comma2 != -1) {
        int method = atResp.substring(actionIdx + 12, comma1).toInt();
        httpCode = atResp.substring(comma1 + 1, comma2).toInt();
        int endNum = comma2 + 1;
        while (endNum < atResp.length() && isDigit(atResp.charAt(endNum))) endNum++;
        dataLen = atResp.substring(comma2 + 1, endNum).toInt();
        Serial.printf("[CONFIG] HTTP status: method=%d code=%d size=%d (expect method=%d)\n",
                      method, httpCode, dataLen, expectedMethod);
        return true;
      }
    }
    delay(50);
  }
  Serial.println("[CONFIG] HTTP status: timeout waiting for +HTTPACTION");
  return false;
}

// ACK only — NEVER write configurationVersion (that rolled parent updates back to v1).
bool reportSosSyncStatus(const char* status) {
  if (status == nullptr || status[0] == '\0') return false;
  Serial.printf("[CONFIG] Reporting synchronizationStatus=%s (appliedVer=%ld)\n",
                status, dynamicConfigVersion);
  String response;
  flushModemBuffer();

  String rfcTimestamp = getNetworkTimeRFC3339();
  String jsonBody = "{\"fields\":{";
  jsonBody += "\"synchronizationStatus\":{\"stringValue\":\"";
  jsonBody += status;
  jsonBody += "\"},";
  jsonBody += "\"configSyncedAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
  jsonBody += "\"appliedAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
  jsonBody += "\"configSyncedVersion\":{\"integerValue\":\"" + String(dynamicConfigVersion) + "\"},";
  jsonBody += "\"appliedConfigurationVersion\":{\"integerValue\":\"" + String(dynamicConfigVersion) + "\"},";
  jsonBody += "\"deviceId\":{\"stringValue\":\"" + String(DEVICE_ID) + "\"},";
  jsonBody += "\"updatedAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"}";
  jsonBody += "}}";

  String url = "https://firestore.googleapis.com/v1/projects/";
  url += FIREBASE_PROJECT_ID;
  url += "/databases/%28default%29/documents/devices/";
  url += DEVICE_ID;
  url += "?updateMask.fieldPaths=synchronizationStatus";
  url += "&updateMask.fieldPaths=configSyncedAt";
  url += "&updateMask.fieldPaths=appliedAt";
  url += "&updateMask.fieldPaths=configSyncedVersion";
  url += "&updateMask.fieldPaths=appliedConfigurationVersion";
  url += "&updateMask.fieldPaths=deviceId";
  url += "&updateMask.fieldPaths=updatedAt&key=";
  url += FIREBASE_API_KEY;

  sendATCommand("AT+HTTPTERM", response, 2000);
  delay(150);
  sendATCommand("AT+CSSLCFG=\"authmode\",0,0", response, 2000);
  sendATCommand("AT+CSSLCFG=\"sslversion\",0,4", response, 2000);
  sendATCommand("AT+CSSLCFG=\"ignorelocaltime\",0,1", response, 2000);
  sendATCommand("AT+CSSLCFG=\"enableSNI\",0,1", response, 2000);

  if (!sendATCommand("AT+HTTPINIT", response, 4000)) {
    Serial.println("[CONFIG] SYNC ACK HTTPINIT failed.");
    return false;
  }
  sendATCommand("AT+HTTPSSL=1", response, 2000);
  if (!sendATCommand("AT+HTTPPARA=\"CID\",1", response, 2000)) {
    if (!sendATCommand("AT+HTTPPARA=\"CID\",0", response, 2000)) {
      Serial.println("[CONFIG] CID skipped for sync ACK");
    }
  }
  sendATCommand("AT+HTTPPARA=\"SSLCFG\",0", response, 2000);
  sendATCommand("AT+HTTPPARA=\"URL\",\"" + url + "\"", response, 2000);
  sendATCommand("AT+HTTPPARA=\"CONTENT\",\"application/json\"", response, 2000);

  modemSerial.println("AT+HTTPDATA=" + String(jsonBody.length()) + ",10000");
  delay(200);
  modemSerial.print(jsonBody);
  delay(400);
  modemSerial.println("AT+HTTPACTION=5");
  int httpCode = -1;
  int dataLen = 0;
  bool got = waitHttpActionResult(5, httpCode, dataLen, 20000UL);
  sendATCommand("AT+HTTPTERM", response, 2000);
  if (!got || (httpCode != 200 && httpCode != 201)) {
    Serial.printf("[CONFIG] Sync ACK failed. Modem error / HTTP %d. Keeping local apply if any.\n",
                  httpCode);
    return false;
  }
  Serial.printf("[CONFIG] %s acknowledgment confirmed.\n", status);
  return true;
}

bool applySosConfigAtomic(long remoteVer, const String& primary,
                          const String& secondary, const String& parentUid,
                          bool forceApply) {
  Serial.printf("[CONFIG] Local version: %ld\n", dynamicConfigVersion);
  Serial.printf("[CONFIG] Remote version: %ld\n", remoteVer);

  String newCsv = "";
  if (primary.length() > 0) {
    newCsv = primary;
    if (secondary.length() > 0 && secondary != primary) {
      newCsv += ",";
      newCsv += secondary;
    }
  }

  // Firestore (parent app) is authoritative for version + numbers.
  // Never invent local versions when remoteVer==0 — that made ESP32 skip
  // newer parent updates (local 7 vs remote 5).
  const bool versionSame = (remoteVer > 0 && remoteVer == dynamicConfigVersion);
  const bool phonesChanged =
      (primary != dynamicParentPhone) || (newCsv != dynamicGuardianPhonesCsv);

  if (!forceApply && versionSame && !phonesChanged) {
    // Already applied — do NOT PATCH SYNCED every poll (wastes cellular/modem time).
    Serial.println("[CONFIG] Already on latest configuration.");
    return true;
  }
  if (!forceApply && remoteVer <= 0 && !phonesChanged) {
    Serial.println("[CONFIG] Remote has no configurationVersion and phones unchanged.");
    return true;
  }
  if (remoteVer > 0 && remoteVer != dynamicConfigVersion) {
    Serial.println("[CONFIG] New configuration detected.");
  } else if (forceApply || phonesChanged) {
    Serial.println("[CONFIG] Applying configuration (force/phone change).");
  }

  Serial.println("[CONFIG] Validating primary recipient...");
  if (primary.length() == 0) {
    Serial.println("[CONFIG] Primary validation FAIL — empty. Keeping last verified configuration.");
    reportSosSyncStatus("FAILED");
    return false;
  }
  Serial.printf("[CONFIG] Validating primary recipient... OK %s\n",
                maskPhoneForLog(primary).c_str());
  if (secondary.length() > 0) {
    Serial.printf("[CONFIG] Validating secondary recipient... OK %s\n",
                  maskPhoneForLog(secondary).c_str());
  } else {
    Serial.println("[CONFIG] Secondary recipient: none (removed/cleared).");
  }

  // Adopt remote version when present. Legacy docs without a version stay at
  // local ver (or 1) — never bump past Firestore with a phantom local version.
  const long applyVer = (remoteVer > 0)
                            ? remoteVer
                            : ((dynamicConfigVersion > 0) ? dynamicConfigVersion : 1L);
  Serial.println("[CONFIG] Saving configuration to NVS...");
  if (!sosPrefs.begin("sos", false)) {
    Serial.println("[CONFIG] NVS save FAIL — keeping last verified configuration.");
    reportSosSyncStatus("FAILED");
    return false;
  }
  sosPrefs.putString("primary", primary);
  sosPrefs.putString("csv", newCsv);
  sosPrefs.putString("parentUid", parentUid.length() ? parentUid : dynamicParentUid);
  sosPrefs.putLong("cfgVer", applyVer);
  sosPrefs.end();

  // Atomic RAM replace only after NVS confirmed.
  dynamicParentPhone = primary;
  dynamicGuardianPhonesCsv = newCsv;
  dynamicConfigVersion = applyVer;
  if (parentUid.length() > 0) dynamicParentUid = parentUid;

  Serial.println("[CONFIG] Configuration persisted to NVS.");
  Serial.println("[CONFIG] Active recipients updated successfully.");
  Serial.printf("[CONFIG] Applied configuration version: %ld\n", dynamicConfigVersion);
  if (!reportSosSyncStatus("SYNCED")) {
    Serial.println("[CONFIG] Local apply OK but Firestore SYNCED ACK failed.");
  } else {
    Serial.printf("[CONFIG] Synchronization confirmed: version %ld\n", dynamicConfigVersion);
  }
  return true;
}

// Syncs real coordinates directly to Firestore devices/safewalk_device_001 document.
// LBS tower pins are often kilometers off — never overwrite a better map pin
// (FRESH_GPS / phone_gps_exact) with LBS; only refresh presence (lastSeen).
bool syncDeviceCoordinatesToFirestore(double lat, double lon) {
  if (!isValidLatLon(lat, lon)) return false;

  const bool lbsOnly =
      (globalLocationSource == "LBS_APPROXIMATE" ||
       globalLocationSource == "device_lbs" ||
       globalLocationSource == "lbs");

  // Normalize source labels for Flutter / Cloud Functions freshness logic.
  String firestoreSource = globalLocationSource;
  if (globalLocationSource == "FRESH_GPS") {
    firestoreSource = "device_gps";
  } else if (globalLocationSource == "LBS_APPROXIMATE") {
    firestoreSource = "device_lbs";
  }

  Serial.printf(
      "[DEVICE SYNC] Updating Firestore (%s): Lat: %.7f, Lon: %.7f%s\n",
      firestoreSource.c_str(),
      lat,
      lon,
      lbsOnly ? " [presence only — skip LBS map overwrite]" : "");
  String response;
  flushModemBuffer();

  String rfcTimestamp = getNetworkTimeRFC3339();
  String jsonBody = "{\"fields\":{";
  String urlMask;
  if (lbsOnly) {
    // Keep Online/Offline honest without moving the map to a cell tower.
    jsonBody += "\"status\":{\"stringValue\":\"active\"},";
    jsonBody += "\"lastSeen\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
    jsonBody += "\"updatedAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"}";
    jsonBody += "}}";
    urlMask =
        "?updateMask.fieldPaths=status&updateMask.fieldPaths=lastSeen&updateMask.fieldPaths=updatedAt&key=";
  } else {
    jsonBody += "\"location\":{\"stringValue\":\"" + String(lat, 7) + ", " + String(lon, 7) + "\"},";
    jsonBody += "\"coordinates\":{\"geoPointValue\":{\"latitude\":" + String(lat, 7) + ",\"longitude\":" + String(lon, 7) + "}},";
    jsonBody += "\"latitude\":{\"doubleValue\":" + String(lat, 7) + "},";
    jsonBody += "\"longitude\":{\"doubleValue\":" + String(lon, 7) + "},";
    jsonBody += "\"locationSource\":{\"stringValue\":\"" + firestoreSource + "\"},";
    jsonBody += "\"status\":{\"stringValue\":\"active\"},";
    jsonBody += "\"lastSeen\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
    jsonBody += "\"lastGpsUpdate\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
    jsonBody += "\"lastLocationUpdate\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
    jsonBody += "\"updatedAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"}";
    jsonBody += "}}";
    urlMask =
        "?updateMask.fieldPaths=location&updateMask.fieldPaths=coordinates"
        "&updateMask.fieldPaths=latitude&updateMask.fieldPaths=longitude"
        "&updateMask.fieldPaths=locationSource&updateMask.fieldPaths=status"
        "&updateMask.fieldPaths=lastSeen&updateMask.fieldPaths=lastGpsUpdate"
        "&updateMask.fieldPaths=lastLocationUpdate&updateMask.fieldPaths=updatedAt&key=";
  }

  String url = "https://firestore.googleapis.com/v1/projects/";
  url += FIREBASE_PROJECT_ID;
  // Percent-encode (default) — raw parentheses break AT+HTTPPARA on A7670.
  url += "/databases/%28default%29/documents/devices/";
  url += DEVICE_ID;
  url += urlMask;
  url += FIREBASE_API_KEY;

  sendATCommand("AT+HTTPTERM", response, 2000);
  delay(300);
  sendATCommand("AT+CSSLCFG=\"authmode\",0,0", response, 2000);
  sendATCommand("AT+CSSLCFG=\"sslversion\",0,4", response, 2000);
  sendATCommand("AT+CSSLCFG=\"ignorelocaltime\",0,1", response, 2000);
  sendATCommand("AT+CSSLCFG=\"enableSNI\",0,1", response, 2000);

  if (!sendATCommand("AT+HTTPINIT", response, 4000)) return false;
  sendATCommand("AT+HTTPSSL=1", response, 2000);
  if (!sendATCommand("AT+HTTPPARA=\"CID\",1", response, 2000)) {
    sendATCommand("AT+HTTPPARA=\"CID\",0", response, 2000);
  }
  sendATCommand("AT+HTTPPARA=\"SSLCFG\",0", response, 2000);
  sendATCommand("AT+HTTPPARA=\"URL\",\"" + url + "\"", response, 2000);
  sendATCommand("AT+HTTPPARA=\"CONTENT\",\"application/json\"", response, 2000);

  modemSerial.println("AT+HTTPDATA=" + String(jsonBody.length()) + ",10000");
  delay(200);
  modemSerial.print(jsonBody);
  delay(500);

  // A7670: 5 = PATCH (2 is HEAD — previously broke continuous walking updates).
  modemSerial.println("AT+HTTPACTION=5");
  int httpCode = -1;
  int dataLen = 0;
  bool gotAction = waitHttpActionResult(5, httpCode, dataLen, 12000UL);
  sendATCommand("AT+HTTPTERM", response, 2000);
  if (!gotAction || httpCode < 200 || httpCode >= 300) {
    Serial.printf("[DEVICE SYNC] Firestore PATCH failed (code=%d)\n", httpCode);
    return false;
  }
  Serial.printf("[DEVICE SYNC] Firestore PATCH OK (code=%d)\n", httpCode);
  return true;
}

// Device is online but GNSS has no sky view (typical on a laptop desk).
// Do not invent coordinates or overwrite a better pin.
bool syncNoGpsFixToFirestore() {
  String rfcTimestamp = getNetworkTimeRFC3339();
  String jsonBody = "{\"fields\":{";
  jsonBody += "\"locationSource\":{\"stringValue\":\"no_gps_fix\"},";
  jsonBody += "\"gpsFixStatus\":{\"stringValue\":\"NO_FIX\"},";
  jsonBody += "\"status\":{\"stringValue\":\"active\"},";
  jsonBody += "\"lastSeen\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
  jsonBody += "\"updatedAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"}";
  jsonBody += "}}";
  String urlMask =
      "?updateMask.fieldPaths=locationSource&updateMask.fieldPaths=gpsFixStatus"
      "&updateMask.fieldPaths=status&updateMask.fieldPaths=lastSeen"
      "&updateMask.fieldPaths=updatedAt&key=";

  Serial.println("[FIREBASE] Location upload started (no_gps_fix presence)");
  String response;
  flushModemBuffer();

  String url = "https://firestore.googleapis.com/v1/projects/";
  url += FIREBASE_PROJECT_ID;
  url += "/databases/%28default%29/documents/devices/";
  url += DEVICE_ID;
  url += urlMask;
  url += FIREBASE_API_KEY;

  sendATCommand("AT+HTTPTERM", response, 2000);
  delay(200);
  if (!sendATCommand("AT+HTTPINIT", response, 4000)) {
    Serial.println("[FIREBASE] Location upload failed");
    return false;
  }
  sendATCommand("AT+HTTPSSL=1", response, 2000);
  if (!sendATCommand("AT+HTTPPARA=\"CID\",1", response, 2000)) {
    sendATCommand("AT+HTTPPARA=\"CID\",0", response, 2000);
  }
  sendATCommand("AT+HTTPPARA=\"SSLCFG\",0", response, 2000);
  sendATCommand("AT+HTTPPARA=\"URL\",\"" + url + "\"", response, 2000);
  sendATCommand("AT+HTTPPARA=\"CONTENT\",\"application/json\"", response, 2000);

  modemSerial.println("AT+HTTPDATA=" + String(jsonBody.length()) + ",10000");
  delay(200);
  modemSerial.print(jsonBody);
  delay(400);
  modemSerial.println("AT+HTTPACTION=5");
  int httpCode = -1;
  int dataLen = 0;
  bool gotAction = waitHttpActionResult(5, httpCode, dataLen, 12000UL);
  sendATCommand("AT+HTTPTERM", response, 2000);
  if (!gotAction || httpCode < 200 || httpCode >= 300) {
    Serial.printf("[FIREBASE] Location upload failed (code=%d)\n", httpCode);
    return false;
  }
  Serial.println("[FIREBASE] Location upload success (no_gps_fix)");
  return true;
}

// Emergency location priority (bounded time — never blocks SMS forever):
// 1) Fresh valid GPS (<= GPS_FRESH_MAX_MS)
// 2) Live GNSS/NMEA attempt within GPS_SOS_FIX_WAIT_MS
// 3) Recent valid GPS cache as last_known (<= GPS_RECENT_CACHE_MS)
// 4) Live / cached LBS as LBS_APPROXIMATE
// 5) No coordinates (SMS still sends)
bool getGPSLocation(double& lat, double& lon) {
  lat = 0.0;
  lon = 0.0;
  Serial.println("[GPS] Requesting fresh location...");

  // Drain external L76K NMEA first (cheap, no AT).
  processGPSStream();

  unsigned long gpsAge = gpsFixAgeMs();
  if (globalHasGPSFix && isValidLatLon(globalCurrentLat, globalCurrentLon) &&
      gpsAge <= GPS_FRESH_MAX_MS) {
    lat = globalCurrentLat;
    lon = globalCurrentLon;
    globalLocationSource = "FRESH_GPS";
    Serial.println("[GPS] Coordinates validated.");
    Serial.printf("[GPS] Fix age: %lu seconds\n", gpsAge / 1000UL);
    Serial.println("[ALERT] Using fresh GPS location.");
    return true;
  }

  // Bounded live attempt: power GNSS correctly, poll NMEA + info command.
  Serial.println("[GPS] Waiting for fix...");
  ensureGnssPoweredForSos();
  unsigned long waitStart = millis();
  bool gotFresh = false;
  while (millis() - waitStart < GPS_SOS_FIX_WAIT_MS) {
    serviceSosButtons();  // allow FALSE_ALARM hold during GPS wait
    if (sosCancelRequested) {
      Serial.println("[GPS] Aborting fix wait — FALSE_ALARM cancel latched.");
      break;
    }
    processGPSStream();
    processModemNmeaStream();
    if (globalHasGPSFix && isValidLatLon(globalCurrentLat, globalCurrentLon) &&
        gpsFixAgeMs() <= GPS_FRESH_MAX_MS) {
      gotFresh = true;
      break;
    }

    double tLat = 0.0, tLon = 0.0;
    if (gnssInfoCmdSupport != 2 && gnssInfoCmdSupport != -1) {
      if (queryA7670InternalGNSS(tLat, tLon)) {
        gotFresh = true;
        break;
      }
    }
    if (gnssInfoCmdSupport != 1 && gnssInfoCmdSupport != -1) {
      if (queryA7670CGPSINFO(tLat, tLon)) {
        gotFresh = true;
        break;
      }
    }
    // If both commands known-unsupported, stop wasting SOS time.
    if (gnssInfoCmdSupport == -1) break;
    delay(200);
  }

  if (gotFresh && isValidLatLon(globalCurrentLat, globalCurrentLon)) {
    lat = globalCurrentLat;
    lon = globalCurrentLon;
    globalLocationSource = "FRESH_GPS";
    Serial.println("[GPS] Fresh GPS fix acquired.");
    Serial.println("[GPS] Coordinates validated.");
    Serial.printf("[GPS] Fix age: %lu seconds\n", gpsFixAgeMs() / 1000UL);
    Serial.println("[ALERT] Using fresh GPS location.");
    return true;
  }

  Serial.println("[GPS] Fresh fix unavailable within timeout.");

  // Recent satellite cache — clearly labeled last_known (not live GPS).
  gpsAge = gpsFixAgeMs();
  if (globalHasGPSFix && isValidLatLon(globalCurrentLat, globalCurrentLon) &&
      gpsAge <= GPS_RECENT_CACHE_MS) {
    lat = globalCurrentLat;
    lon = globalCurrentLon;
    globalLocationSource = "last_known";
    Serial.printf("[GPS] Cached location age: %lu seconds\n", gpsAge / 1000UL);
    Serial.println("[GPS] Using valid fallback location.");
    Serial.println("[ALERT] Using last-known GPS (not live).");
    return true;
  }
  if (globalHasGPSFix && gpsAge != ULONG_MAX) {
    Serial.printf("[GPS] Cached location age: %lu seconds\n", gpsAge / 1000UL);
    Serial.println("[GPS] Cached location rejected: stale.");
  }

  // LBS fallback (live, then short-lived cache).
  Serial.println("[GPS] Trying LBS fallback.");
  if (queryA7670CellularLBS(lat, lon) && isValidLatLon(lat, lon)) {
    globalLocationSource = "LBS_APPROXIMATE";
    Serial.println("[GPS] Using valid fallback location.");
    Serial.println("[ALERT] Using LBS approximate location.");
    return true;
  }
  unsigned long lbsAge = lbsFixAgeMs();
  if (lbsAge <= GPS_RECENT_CACHE_MS && isValidLatLon(globalLbsLat, globalLbsLon)) {
    lat = globalLbsLat;
    lon = globalLbsLon;
    globalLocationSource = "LBS_APPROXIMATE";
    Serial.printf("[GPS] Cached location age: %lu seconds\n", lbsAge / 1000UL);
    Serial.println("[GPS] Using valid fallback location.");
    Serial.println("[ALERT] Using LBS approximate location.");
    return true;
  }

  lat = 0.0;
  lon = 0.0;
  globalLocationSource = "none";
  Serial.println("[ALERT] Location unavailable.");
  Serial.println("[ALERT] Sending emergency SMS without blocking.");
  return false;
}

// Checks network connection status and registers GPRS data using TinyGSM
bool setupNetwork() {
  String response;
  Serial.println("[NETWORK] Checking network registration...");
  
  // Verify SIM ready state
  sendATCommand("AT+CPIN?", response);
  if (response.indexOf("READY") == -1) {
    Serial.println("[NETWORK] ERROR: SIM is not ready!");
    return false;
  }
  
  // Auto-detect APN based on SIM card IMSI
  activeAPN = detectAPN();

  // Define PDP context 1 with APN
  String setAPNCommand = "AT+CGDCONT=1,\"IP\",\"" + activeAPN + "\"";
  sendATCommand(setAPNCommand, response);
  
  // Wait up to 15 seconds for network registration (CGREG/CREG)
  int retries = 15;
  bool registered = false;
  while (retries > 0) {
    sendATCommand("AT+CGREG?", response);
    Serial.printf("[NETWORK] CGREG Status: %s\n", response.c_str());
    // Look for registration: home (1) or roaming (5)
    if (response.indexOf(",1") != -1 || response.indexOf(",5") != -1) {
      registered = true;
      break;
    }
    delay(1000);
    retries--;
  }
  
  if (!registered) {
    Serial.println("[NETWORK] Failed to register on GPRS/LTE network. Fallback to manual registration check...");
    sendATCommand("AT+CREG?", response);
    Serial.printf("[NETWORK] CREG Status: %s\n", response.c_str());
  }

  Serial.println("[NETWORK] Connecting GPRS using TinyGSM...");
  // TinyGSM handles context activation and GPRS attachment internally
  if (!modem.gprsConnect(activeAPN.c_str())) {
    Serial.println("[NETWORK] GPRS connection failed!");
    return false;
  }

  IPAddress localIP = modem.localIP();
  Serial.print("[NETWORK] GPRS Connected. Local IP: ");
  Serial.println(localIP);
  
  // Give GPRS connection a moment to stabilize
  delay(2000);

  // Activate App Network for internal TCP/IP services (HTTP/HTTPS/DNS)
  // Some A7670 firmware versions use AT+CNACT, while others use AT+NETOPEN.
  Serial.println("[NETWORK] Activating App Network interface...");
  bool netOpen = false;
  
  sendATCommand("AT+CNACT=1,1", response, 6000);
  if (response.indexOf("OK") != -1) {
    Serial.println("[NETWORK] App Network activated via CNACT.");
    netOpen = true;
  } else {
    Serial.println("[NETWORK] CNACT failed or unsupported. Trying NETOPEN fallback...");
    sendATCommand("AT+NETOPEN", response, 6000);
    if (response.indexOf("OK") != -1 || response.indexOf("Already open") != -1) {
      Serial.println("[NETWORK] App Network activated via NETOPEN.");
      netOpen = true;
    }
  }

  // Print network interface status for diagnostics
  if (netOpen) {
    sendATCommand("AT+CNACT?", response, 2000);
    Serial.printf("[NETWORK] CNACT status: %s\n", response.c_str());
    sendATCommand("AT+NETOPEN?", response, 2000);
    Serial.printf("[NETWORK] NETOPEN status: %s\n", response.c_str());

    // Auto-sync real network time via NITZ and NTP (UTC+8 Philippine Time = +32 quarter-hours)
    sendATCommand("AT+CTZU=1", response, 2000);
    sendATCommand("AT+CNTP=\"time.google.com\",32", response, 3000);
    sendATCommand("AT+CNTP", response, 5000);
  } else {
    Serial.println("[NETWORK] WARNING: Failed to activate App Network interface!");
  }

  // Fetch device configuration dynamically from Firestore
  fetchDeviceConfig();

  return true;
}

// Sends the SOS alert metadata directly to Firestore via HTTPS REST API
// Uses the SIMCom A7670 native AT+HTTP stack (correct command set for this modem)
bool triggerFirebaseAlert(double lat, double lon, const String& triggerType,
                          const String& statusOverride) {
  // Emergency path: avoid an extra HTTPS GET when linking is already cached.
  // A second fetch after SMS often leaves the A7670 HTTP stack stuck so the
  // alert POST never reaches Firestore (SMS works, app map/notification do not).
  if (dynamicParentUid.length() == 0 && dynamicStudentUid.length() == 0) {
    fetchDeviceConfig();
  } else {
    Serial.println("[FIREBASE] Using cached parent/student link — skip config GET.");
  }

  Serial.println("[FIREBASE] Initiating HTTPS via modem AT+HTTPINIT...");
  String response;

  // Safety flush — clear any leftover UART bytes before starting HTTP commands
  flushModemBuffer();
  ensureModemResponsive("before Firebase alert");
  if (!ensureAppNetwork()) {
    Serial.println("[FIREBASE] Packet data unavailable — will still attempt HTTPS with recover.");
  }

  // Get timestamp from cellular network
  String rfcTimestamp = getNetworkTimeRFC3339();

  const bool asFalseAlarm =
      (statusOverride == "false_alarm" || statusOverride == "FALSE_ALARM");
  String alertMsg;
  if (asFalseAlarm || triggerType == "button_false_alarm") {
    alertMsg =
        "SAFEWALK FALSE ALARM: SOS button held 3+ seconds — no emergency SMS sent.";
  } else if (triggerType == "voice_help") {
    alertMsg = "EMERGENCY: Your child is in danger! Voice distress '" +
               lastVoiceKeyword + "' detected by microphone.";
  } else {
    alertMsg =
        "EMERGENCY: Your child is in danger! SOS tactile button pressed.";
  }

  // Prefer live args, then already-cached device location — never invent coords.
  double alertLat = lat;
  double alertLon = lon;
  if (!isValidLatLon(alertLat, alertLon) && isValidLatLon(globalCurrentLat, globalCurrentLon)) {
    alertLat = globalCurrentLat;
    alertLon = globalCurrentLon;
  } else if (!isValidLatLon(alertLat, alertLon) && isValidLatLon(globalLbsLat, globalLbsLon)) {
    alertLat = globalLbsLat;
    alertLon = globalLbsLon;
  }
  const bool haveCoords = isValidLatLon(alertLat, alertLon);

  // Construct JSON body
  String jsonBody = "{\"fields\":{";
  String alertFullName = (dynamicStudentName.length() > 0)
      ? dynamicStudentName
      : String(DEVICE_NAME);
  // Normalize for app/Cloud Function marker logic (device_gps / device_lbs).
  String locSource = "device_gps";
  if (globalLocationSource == "LBS_APPROXIMATE") {
    locSource = "device_lbs";
  } else if (globalLocationSource == "last_known") {
    locSource = "last_known";
  } else if (globalLocationSource == "none" || globalLocationSource.length() == 0) {
    locSource = haveCoords ? "device_gps" : "none";
  } else if (globalLocationSource == "FRESH_GPS" || globalLocationSource == "device_gps") {
    locSource = "device_gps";
  } else {
    locSource = globalLocationSource;
  }

  jsonBody += "\"deviceId\":{\"stringValue\":\"" + String(DEVICE_ID) + "\"},";
  jsonBody += "\"uid\":{\"stringValue\":\"" + (dynamicStudentUid.length() > 0 ? dynamicStudentUid : String(DEVICE_ID)) + "\"},";
  jsonBody += "\"studentUid\":{\"stringValue\":\"" + (dynamicStudentUid.length() > 0 ? dynamicStudentUid : String(DEVICE_ID)) + "\"},";
  jsonBody += "\"fullName\":{\"stringValue\":\"" + alertFullName + "\"},";
  jsonBody += "\"deviceName\":{\"stringValue\":\"" + String(DEVICE_NAME) + "\"},";
  if (devicePhoneNumber.length() > 0) {
    jsonBody += "\"phoneNumber\":{\"stringValue\":\"" + devicePhoneNumber + "\"},";
  }
  if (dynamicParentUid.length() > 0) {
    jsonBody += "\"parentUid\":{\"stringValue\":\"" + dynamicParentUid + "\"},";
  }
  if (dynamicParentPhone.length() > 0) {
    jsonBody += "\"parentPhoneNumber\":{\"stringValue\":\"" + dynamicParentPhone + "\"},";
  }
  if (dynamicGuardianPhonesCsv.length() > 0) {
    jsonBody += "\"guardianPhonesCsv\":{\"stringValue\":\"" + dynamicGuardianPhonesCsv + "\"},";
  }
  String initialStatus = asFalseAlarm ? "false_alarm" : "active";
  jsonBody += "\"type\":{\"stringValue\":\"" + triggerType + "\"},";
  jsonBody += "\"severity\":{\"stringValue\":\"high\"},";
  jsonBody += "\"status\":{\"stringValue\":\"" + initialStatus + "\"},";
  if (asFalseAlarm || triggerType == "button_false_alarm") {
    jsonBody += "\"falseAlarm\":{\"booleanValue\":true},";
    jsonBody += "\"cancellationSource\":{\"stringValue\":\"PHYSICAL_BUTTON_LONG_PRESS\"},";
    jsonBody +=
        "\"cancellationReason\":{\"stringValue\":\"SOS button held ≥3s — classified FALSE_ALARM before SOS\"},";
    jsonBody += "\"falseAlarmAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
    jsonBody += "\"falseAlarmBy\":{\"stringValue\":\"" + String(DEVICE_ID) + "\"},";
  }
  jsonBody += "\"message\":{\"stringValue\":\"" + alertMsg + "\"},";
  if (haveCoords) {
    jsonBody += "\"location\":{\"stringValue\":\"" + String(alertLat, 7) + ", " + String(alertLon, 7) + "\"},";
    jsonBody += "\"coordinates\":{\"geoPointValue\":{";
    jsonBody += "\"latitude\":" + String(alertLat, 7) + ",";
    jsonBody += "\"longitude\":" + String(alertLon, 7);
    jsonBody += "}},";
    jsonBody += "\"latitude\":{\"doubleValue\":" + String(alertLat, 7) + "},";
    jsonBody += "\"longitude\":{\"doubleValue\":" + String(alertLon, 7) + "},";
  } else {
    // Do not publish 0,0 — Cloud Function / app can backfill from device cache.
    jsonBody += "\"location\":{\"stringValue\":\"pending\"},";
  }
  jsonBody += "\"timestamp\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
  jsonBody += "\"locationSource\":{\"stringValue\":\"" + locSource + "\"},";
  jsonBody += "\"triggeredBy\":{\"stringValue\":\"iot_device\"},";
  jsonBody += "\"voiceKeyword\":{\"stringValue\":\"" + lastVoiceKeyword + "\"},";
  jsonBody += "\"smsSubmissionStatus\":{\"stringValue\":\"" + lastSmsSubmissionStatus + "\"},";
  jsonBody += "\"smsDeliveryNote\":{\"stringValue\":\"submitted_means_carrier_accepted_not_handset_delivery\"}";
  jsonBody += "}}";

  if (haveCoords) {
    Serial.printf("[FIREBASE] Alert coords: %.6f,%.6f source=%s parent=%s student=%s\n",
                  alertLat, alertLon, locSource.c_str(),
                  dynamicParentUid.length() ? "yes" : "no",
                  dynamicStudentUid.length() ? "yes" : "no");
  } else {
    Serial.printf("[FIREBASE] Alert coords: pending source=%s parent=%s student=%s\n",
                  locSource.c_str(),
                  dynamicParentUid.length() ? "yes" : "no",
                  dynamicStudentUid.length() ? "yes" : "no");
  }

  // Deterministic doc id so long-press cancel can PATCH the same event.
  if (activeAlertDocId.length() == 0) {
    activeAlertDocId = String(DEVICE_ID);
    activeAlertDocId += "_";
    activeAlertDocId += String(millis());
  }

  // Build full Firestore URL (%28default%29 — raw parentheses break AT+HTTPPARA on A7670)
  String url = "https://firestore.googleapis.com/v1/projects/";
  url += FIREBASE_PROJECT_ID;
  url += "/databases/%28default%29/documents/emergency_alerts?documentId=";
  url += activeAlertDocId;
  url += "&key=";
  url += FIREBASE_API_KEY;

  // HTTPS POST with recover+retry. SIMCom 715 (network/SSL) is common after SMS
  // or a stale PDP — do not treat non-2xx as Firebase success.
  const int kMaxFirebaseHttpAttempts = 3;
  for (int attempt = 1; attempt <= kMaxFirebaseHttpAttempts; attempt++) {
    Serial.printf("[FIREBASE] Alert POST attempt %d/%d\n", attempt,
                  kMaxFirebaseHttpAttempts);
    flushModemBuffer();

    // Step 1: Terminate any previous HTTP session
    sendATCommand("AT+HTTPTERM", response, 3000);
    delay(attempt == 1 ? 400 : 700);

    // Step 2: SSL context 0 — no cert store on cellular; authmode=0
    // Attempt 1: sslversion=4 (ALL). Later attempts: TLS1.2 after recover.
    const int sslVersion = (attempt == 1) ? 4 : 3;
    sendATCommand("AT+CSSLCFG=\"authmode\",0,0", response, 3000);
    sendATCommand("AT+CSSLCFG=\"sslversion\",0," + String(sslVersion), response, 3000);
    sendATCommand("AT+CSSLCFG=\"ignorelocaltime\",0,1", response, 3000);
    sendATCommand("AT+CSSLCFG=\"enableSNI\",0,1", response, 3000);
    Serial.printf("[FIREBASE] SSL context ready (sslversion=%d, no cert verify).\n",
                  sslVersion);

    // Step 3: Initialize HTTP service
    if (!sendATCommand("AT+HTTPINIT", response, 5000)) {
      Serial.println("[FIREBASE] AT+HTTPINIT failed: " + response);
      if (attempt < kMaxFirebaseHttpAttempts) {
        recoverAppNetworkForHttps(-1);
        continue;
      }
      return false;
    }
    Serial.println("[FIREBASE] HTTP service initialized.");

    // Step 4–8: HTTPS session params
    sendATCommand("AT+HTTPSSL=1", response, 3000);
    if (!sendATCommand("AT+HTTPPARA=\"CID\",1", response, 3000)) {
      sendATCommand("AT+HTTPPARA=\"CID\",0", response, 3000);
    }
    sendATCommand("AT+HTTPPARA=\"SSLCFG\",0", response, 3000);
    sendATCommand("AT+HTTPPARA=\"URL\",\"" + url + "\"", response, 3000);
    sendATCommand("AT+HTTPPARA=\"CONTENT\",\"application/json\"", response, 3000);

    modemSerial.println("AT+HTTPDATA=" + String(jsonBody.length()) + ",20000");

    unsigned long t = millis();
    String atResp = "";
    bool gotDownload = false;
    while (millis() - t < 8000) {
      while (modemSerial.available()) {
        char c = modemSerial.read();
        atResp += c;
      }
      if (atResp.indexOf("DOWNLOAD") != -1) {
        gotDownload = true;
        break;
      }
      delay(100);
    }

    if (!gotDownload) {
      Serial.println("[FIREBASE] HTTPDATA prompt failed: " + atResp);
      sendATCommand("AT+HTTPTERM", response, 3000);
      if (attempt < kMaxFirebaseHttpAttempts) {
        recoverAppNetworkForHttps(-1);
        continue;
      }
      return false;
    }

    // Chunk JSON to avoid UART FIFO overflow
    size_t totalLen = jsonBody.length();
    size_t sent = 0;
    while (sent < totalLen) {
      size_t toSend = (totalLen - sent > 512) ? 512 : (totalLen - sent);
      modemSerial.print(jsonBody.substring(sent, sent + toSend));
      sent += toSend;
      delay(5);
    }
    delay(800);

    atResp = "";
    t = millis();
    while (millis() - t < 5000) {
      while (modemSerial.available()) {
        char c = modemSerial.read();
        atResp += c;
      }
      if (atResp.indexOf("OK") != -1) break;
      delay(100);
    }
    Serial.println("[FIREBASE] Data staged. Sending POST request...");

    modemSerial.println("AT+HTTPACTION=1");

    int httpCode = -1;
    int dataLen = 0;
    Serial.println("[FIREBASE] Waiting for server response (up to 60s)...");
    bool gotAction = waitHttpActionResult(1, httpCode, dataLen, 60000UL);
    sendATCommand("AT+HTTPTERM", response, 3000);

    if (gotAction && (httpCode == 200 || httpCode == 201)) {
      Serial.printf("[FIREBASE] Alert uploaded successfully! (HTTP %d, attempt %d)\n",
                    httpCode, attempt);
      return true;
    }

    Serial.printf("[FIREBASE] Alert POST failed (got=%d code=%d size=%d attempt=%d)\n",
                  gotAction ? 1 : 0, httpCode, dataLen, attempt);

    // Retry on network/SSL modem codes and timeouts (715 is the usual SOS miss).
    const bool retryable =
        !gotAction || httpCode == 715 || httpCode == 706 || httpCode == 709 ||
        httpCode == 710 || httpCode == 711 || httpCode == 712 || httpCode == 713 ||
        httpCode == 714 || httpCode == 716 || httpCode == 717 || httpCode < 0 ||
        (httpCode >= 500 && httpCode < 600);
    if (attempt < kMaxFirebaseHttpAttempts && retryable) {
      recoverAppNetworkForHttps(httpCode);
      delay(500 * attempt);
      continue;
    }

    Serial.println("[FIREBASE] Giving up — parent app will not see this alert until retry.");
    return false;
  }

  return false;
}



// Configures modem SMS subsystem (Text mode, GSM charset, SMS parameters, URC notifications)
// Wait until CS/EPS registration is home (1) or roaming (5). Empty SMSC + not
// registered is the usual reason +CMGS "succeeds" but the handset never gets SMS.
bool ensureCellularRegisteredForSms(unsigned long timeoutMs) {
  String response;
  unsigned long start = millis();
  int attempt = 0;
  while (millis() - start < timeoutMs) {
    attempt++;
    bool cregOk = false;
    bool ceregOk = false;
    if (sendATCommand("AT+CREG?", response, 2000)) {
      // +CREG: <n>,<stat>  stat 1=home 5=roaming
      int c = response.indexOf("+CREG:");
      if (c != -1) {
        int comma = response.indexOf(',', c);
        if (comma != -1) {
          int stat = response.substring(comma + 1).toInt();
          cregOk = (stat == 1 || stat == 5);
          Serial.printf("[SMS] CREG stat=%d (%s)\n",
                        stat, cregOk ? "registered" : "not registered");
        }
      }
    }
    if (sendATCommand("AT+CEREG?", response, 2000)) {
      int c = response.indexOf("+CEREG:");
      if (c != -1) {
        int comma = response.indexOf(',', c);
        if (comma != -1) {
          int stat = response.substring(comma + 1).toInt();
          ceregOk = (stat == 1 || stat == 5);
          Serial.printf("[SMS] CEREG stat=%d (%s)\n",
                        stat, ceregOk ? "registered" : "not registered");
        }
      }
    }
    if (cregOk || ceregOk) {
      sendATCommand("AT+CSQ", response, 1500);
      Serial.printf("[SMS] Network ready for SMS. CSQ: %s\n",
                    response.length() ? response.c_str() : "<empty>");
      return true;
    }
    if (attempt == 1 || (attempt % 4) == 0) {
      Serial.printf("[SMS] Waiting for cellular registration… (%lu ms)\n",
                    millis() - start);
    }
    delay(1500);
  }
  Serial.println("[SMS] WARNING: Not registered on network — SMS may not reach handset.");
  return false;
}

// If AT+CSCA? is empty, set a PH carrier SMSC from IMSI. Without SMSC the modem
// can still return +CMGS:N while the message never leaves the network.
bool ensureSmscConfigured() {
  String response;
  if (sendATCommand("AT+CSCA?", response, 2500)) {
    int q1 = response.indexOf('"');
    int q2 = (q1 == -1) ? -1 : response.indexOf('"', q1 + 1);
    if (q1 != -1 && q2 > q1 + 5) {
      String existing = response.substring(q1 + 1, q2);
      existing.trim();
      if (existing.length() >= 10) {
        Serial.printf("[SMS] SMSC present: %s\n", maskPhoneForLog(existing).c_str());
        return true;
      }
    }
  }

  String smsc = "+639170000130";  // Globe / TM default
  String carrier = "Globe/TM";
  String imsiResp;
  if (sendATCommand("AT+CIMI", imsiResp, 2500)) {
    String digits = "";
    for (int i = 0; i < imsiResp.length(); i++) {
      if (isDigit(imsiResp.charAt(i))) digits += imsiResp.charAt(i);
    }
    if (digits.startsWith("51502")) {
      smsc = "+639170000130";
      carrier = "Globe/TM";
    } else if (digits.startsWith("51503") || digits.startsWith("51505")) {
      smsc = "+639200001301";
      carrier = "Smart/TNT";
    } else if (digits.startsWith("51518") || digits.startsWith("51566")) {
      smsc = "+639917000030";
      carrier = "DITO";
    }
  }

  Serial.printf("[SMS] SMSC empty — setting %s SMSC %s\n",
                carrier.c_str(), maskPhoneForLog(smsc).c_str());
  String cmd = "AT+CSCA=\"" + smsc + "\",145";
  if (!sendATCommand(cmd, response, 4000)) {
    Serial.printf("[SMS] Failed to set SMSC: %s\n",
                  response.length() ? response.c_str() : "<empty>");
    Serial.println("[SMS] Put this SIM in a phone, send any SMS, then reinsert.");
    return false;
  }
  sendATCommand("AT+CSCA?", response, 2500);
  Serial.printf("[SMS] SMSC after set: %s\n",
                response.length() ? response.c_str() : "<empty>");
  return true;
}

bool setupSMS() {
  Serial.println("[SMS] Initializing SMS subsystem on A7670 modem...");
  String response;

  sendATCommand("AT+CMEE=2", response, 2000);
  sendATCommand("AT+CMGF=1", response, 2000);
  sendATCommand("AT+CSCS=\"GSM\"", response, 2000);
  // fo=17: SMS-SUBMIT without status-report request.
  // SRR (49) + CNMI caused +CMS ERROR on Smart/TNT A7670E-FASE.
  sendATCommand("AT+CSMP=17,167,0,0", response, 2000);
  Serial.printf("[SMS] CSMP (no SRR): %s\n", response.c_str());

  // Prefer Circuit-Switched SMS. Packet-domain SMS (CGSMS=2) commonly returns
  // "+CMS ERROR: unknown error" on PH LTE SIMs even when HTTPS data works.
  sendATCommand("AT+CGSMS=1", response, 2000);
  Serial.printf("[SMS] CGSMS (1=CS preferred): %s\n", response.c_str());

  ensureSmscConfigured();

  // CNMI often returns "Operation not allowed" on this module — skip it.
  Serial.println("[SMS] SMS subsystem configured (fast CS SMS, no delivery-report wait).");
  Serial.println("[SMS] Serial TESTSMS = one test message to configured guardian #1 (no full SOS).");
  return true;
}

void logSmsDiagnostics() {
  String response;
  Serial.println("[SMS] ----- diagnostics -----");
  auto logAt = [&](const char* cmd, unsigned long timeout = 2000) {
    bool ok = sendATCommand(cmd, response, timeout);
    Serial.printf("[MODEM] Command: %s\n", cmd);
    if (response.length() == 0) {
      Serial.printf("[MODEM] Response: <empty/timeout after %lu ms>\n", timeout);
    } else {
      Serial.printf("[MODEM] Response: %s\n", response.c_str());
    }
    Serial.printf("[SMS] %s -> %s\n", cmd, ok ? "OK" : "FAIL");
  };
  logAt("AT+CPIN?");
  logAt("AT+CSQ");
  logAt("AT+CREG?");
  logAt("AT+CEREG?");
  logAt("AT+CGSMS?");
  logAt("AT+CSCA?");
  logAt("AT+CPSI?", 3000);
  logAt("ATI");
  Serial.println("[SMS] ----- end diagnostics -----");
}

void abortPendingSmsPrompt() {
  // ESC cancels an open CMGS '>' prompt so the modem is not left half-open
  modemSerial.write(27);
  delay(300);
  flushModemBuffer();
}

// Mask MSISDN for Serial logs (never print full guardian numbers).
String maskPhoneForLog(const String& phone) {
  if (phone.length() < 7) return "***";
  return phone.substring(0, 4) + String("****") + phone.substring(phone.length() - 3);
}

bool isValidPhMobileIntl(const String& intl) {
  // Philippine mobile: +639XXXXXXXXX (13 chars)
  if (!intl.startsWith("+639") || intl.length() != 13) return false;
  for (int i = 1; i < intl.length(); i++) {
    if (!isDigit(intl.charAt(i))) return false;
  }
  return true;
}

// Cleanses, validates, and converts any raw phone number into standard international format (+639XXXXXXXXX)
String formatPhoneNumberForSMS(const String& inputRaw) {
  String clean = "";
  for (int i = 0; i < inputRaw.length(); i++) {
    char c = inputRaw.charAt(i);
    if (isDigit(c) || (c == '+' && clean.length() == 0)) {
      clean += c;
    }
  }
  // International prefix 00xx → +xx
  if (clean.startsWith("00")) {
    clean = "+" + clean.substring(2);
  }
  if (clean.startsWith("+63") && clean.length() == 13) {
    return clean;
  }
  if (clean.startsWith("63") && clean.length() == 12) {
    return "+" + clean;
  }
  if (clean.startsWith("09") && clean.length() == 11) {
    return "+63" + clean.substring(1);
  }
  if (clean.startsWith("9") && clean.length() == 10) {
    return "+63" + clean;
  }
  return clean;
}

// Convert +639XXXXXXXXX (or already-local) to 09XXXXXXXXX for carrier variants that prefer local MSISDN
String formatPhoneNumberLocalPH(const String& intlOrLocal) {
  String intl = formatPhoneNumberForSMS(intlOrLocal);
  if (intl.startsWith("+63") && intl.length() == 13) {
    return "0" + intl.substring(3);
  }
  return intlOrLocal;
}

// Build deduped recipient list — SOS form only (primary [+ optional secondary]).
// Cap at 2 so legacy CSV junk cannot fan out to extra handsets.
int collectConfiguredSmsRecipients(String* outRecipients, int maxRecipients) {
  if (outRecipients == nullptr || maxRecipients <= 0) return 0;
  const int hardCap = maxRecipients < 2 ? maxRecipients : 2;
  int recipientCount = 0;

  auto addUniqueRecipient = [&](const String& rawNum) {
    if (recipientCount >= hardCap) return;
    String formatted = formatPhoneNumberForSMS(rawNum);
    formatted.trim();
    if (!isValidPhMobileIntl(formatted)) {
      if (formatted.length() > 0) {
        Serial.printf("[SMS] Skipping invalid PH mobile candidate: %s\n", maskPhoneForLog(formatted).c_str());
      }
      return;
    }
    for (int i = 0; i < recipientCount; i++) {
      if (outRecipients[i] == formatted) return;
    }
    outRecipients[recipientCount++] = formatted;
  };

  auto addCsvList = [&](const String& csv) {
    int startIdx = 0;
    int len = csv.length();
    while (startIdx < len && recipientCount < hardCap) {
      int commaIdx = csv.indexOf(',', startIdx);
      int semiIdx = csv.indexOf(';', startIdx);
      int splitIdx = -1;
      if (commaIdx != -1 && semiIdx != -1) splitIdx = (commaIdx < semiIdx) ? commaIdx : semiIdx;
      else if (commaIdx != -1) splitIdx = commaIdx;
      else if (semiIdx != -1) splitIdx = semiIdx;

      if (splitIdx == -1) {
        addUniqueRecipient(csv.substring(startIdx));
        break;
      }
      addUniqueRecipient(csv.substring(startIdx, splitIdx));
      startIdx = splitIdx + 1;
    }
  };

  // Primary SOS number first, then CSV (primary[,secondary] from Parent SOS form).
  if (dynamicParentPhone.length() > 0) {
    addUniqueRecipient(dynamicParentPhone);
  }
  if (dynamicGuardianPhonesCsv.length() > 0) {
    addCsvList(dynamicGuardianPhonesCsv);
  }

  // No hardcoded recipients — missing contact must be fixed in the Parent app.
  if (recipientCount == 0) {
    Serial.println("[SMS] ERROR: No guardian contact configured for this device.");
    Serial.println("[SMS] Parent must set SOS SMS recipients in My Devices; refusing silent hardcoded SMS.");
  } else {
    Serial.printf("[SMS] SOS will go to %d configured recipient(s) only.\n", recipientCount);
  }
  return recipientCount;
}

// Wait for +CDS status report after +CMGS. Does not send another SMS.
SmsOutcome waitForSmsDeliveryReport(int expectedMr) {
  Serial.println("[SMS] SMS submitted to carrier (+CMGS). Waiting for delivery report (+CDS)...");
  Serial.println("[SMS] Note: +CMGS/OK is NOT handset delivery confirmation.");

  String urc = "";
  unsigned long start = millis();
  while (millis() - start < SMS_DELIVERY_REPORT_WAIT_MS) {
    while (modemSerial.available()) {
      urc += (char)modemSerial.read();
    }

    int cdsIdx = urc.indexOf("+CDS:");
    if (cdsIdx != -1) {
      // Text-mode: +CDS: <fo>,<mr>,[<ra>],[<tora>],<scts>,<dt>,<st>
      int lineEnd = urc.indexOf('\n', cdsIdx);
      String line = (lineEnd == -1) ? urc.substring(cdsIdx) : urc.substring(cdsIdx, lineEnd);
      line.trim();
      Serial.printf("[SMS] Delivery report raw: %s\n", line.c_str());

      // Parse comma fields; last numeric field is TP-Status (0 = delivered to SME).
      int st = -1;
      int mr = -1;
      int field = 0;
      int p = line.indexOf(':');
      if (p >= 0) p++;
      while (p >= 0 && p < (int)line.length()) {
        while (p < (int)line.length() && (line.charAt(p) == ' ' || line.charAt(p) == ',')) p++;
        int q = p;
        while (q < (int)line.length() && line.charAt(q) != ',') q++;
        String tok = line.substring(p, q);
        tok.trim();
        if (tok.startsWith("\"")) {
          // skip quoted address / timestamps
        } else if (tok.length() > 0 && isDigit(tok.charAt(0))) {
          if (field == 1) mr = tok.toInt();
          st = tok.toInt(); // keep last numeric non-quoted as candidate status
        }
        field++;
        if (q >= (int)line.length()) break;
        p = q + 1;
      }

      if (expectedMr >= 0 && mr >= 0 && mr != expectedMr) {
        Serial.printf("[SMS] Ignoring CDS for different MR (got %d, expected %d)\n", mr, expectedMr);
        urc = urc.substring(cdsIdx + 5);
        continue;
      }

      if (st == 0) {
        Serial.println("[SMS] Delivery report: DELIVERED to handset (TP-Status=0).");
        lastSmsOutcome = SMS_OUTCOME_DELIVERED;
        return SMS_OUTCOME_DELIVERED;
      }
      if (st > 0) {
        Serial.printf("[SMS] Delivery report: FAILED/pending (TP-Status=%d).\n", st);
        lastSmsOutcome = SMS_OUTCOME_DELIVERY_FAILED;
        return SMS_OUTCOME_DELIVERY_FAILED;
      }
      Serial.println("[SMS] Delivery report received but status could not be parsed.");
      lastSmsOutcome = SMS_OUTCOME_SUBMITTED;
      return SMS_OUTCOME_SUBMITTED;
    }
    delay(40);
  }

  Serial.println("[SMS] Delivery report unavailable (timeout). Carrier may not return +CDS on this network.");
  lastSmsOutcome = SMS_OUTCOME_SUBMITTED;
  return SMS_OUTCOME_SUBMITTED;
}

// Low-level AT+CMGS. smsServiceDomain: 1=CS preferred, 0=CS only, 2=PS preferred, 3=PS only
// primed=true skips repeated CMGF/CSMP/CGSMS setup between guardians in one SOS.
// +CMGS/OK = carrier submission only — NOT handset delivery confirmation.
SmsOutcome sendSMSViaModem(const String& recipient, const String& message, int smsServiceDomain, bool primed) {
  String response;
  lastSmsOutcome = SMS_OUTCOME_FAIL;
  flushModemBuffer();
  abortPendingSmsPrompt();

  // Single GSM-7 segment (160) is required for reliable CS SMS on Smart/TNT + A7670.
  // Multi-part emergency texts were accepted by AT+CMGS but often never reached handsets.
  String safeMsg = message;
  const unsigned int SMS_SINGLE_SEG_MAX = 160;
  if (safeMsg.length() > SMS_SINGLE_SEG_MAX) {
    Serial.printf("[SMS] Truncating body %u -> %u chars (single-segment CS SMS).\n",
                  (unsigned)safeMsg.length(), SMS_SINGLE_SEG_MAX);
    safeMsg = safeMsg.substring(0, SMS_SINGLE_SEG_MAX);
  }

  Serial.printf("[SMS] Sending started -> %s (%u chars)\n",
                maskPhoneForLog(recipient).c_str(), (unsigned)safeMsg.length());

  if (!primed) {
    if (!sendATCommand("AT+CMGF=1", response, 1200)) {
      Serial.printf("[SMS] Modem reported an SMS error: AT+CMGF=1 failed (%s)\n",
                    response.c_str());
      return SMS_OUTCOME_FAIL;
    }
    sendATCommand("AT+CSCS=\"GSM\"", response, 600);
    sendATCommand("AT+CSMP=17,167,0,0", response, 600);
    sendATCommand("AT+CGSMS=" + String(smsServiceDomain), response, 800);
  }

  while (modemSerial.available()) modemSerial.read();

  String sendSmsCmd = "AT+CMGS=\"" + recipient + "\"";
  Serial.printf("[SMS] CMGS -> %s\n", maskPhoneForLog(recipient).c_str());
  modemSerial.println(sendSmsCmd);

  unsigned long start = millis();
  bool gotPrompt = false;
  String promptResponse = "";
  while (millis() - start < 3500) {
    if (modemSerial.available()) {
      char c = modemSerial.read();
      promptResponse += c;
      if (c == '>') {
        gotPrompt = true;
        break;
      }
      if (promptResponse.indexOf("ERROR") != -1) {
        Serial.printf("[SMS] Modem reported an SMS error (CMGS rejected): %s\n",
                      promptResponse.c_str());
        abortPendingSmsPrompt();
        return SMS_OUTCOME_FAIL;
      }
    }
    delay(5);
  }

  if (!gotPrompt) {
    Serial.printf("[SMS] Modem reported an SMS error (no '>' prompt): %s\n",
                  promptResponse.c_str());
    abortPendingSmsPrompt();
    return SMS_OUTCOME_FAIL;
  }

  delay(40);
  modemSerial.print(safeMsg);
  delay(40);
  modemSerial.write(26); // Ctrl+Z

  response = "";
  start = millis();
  unsigned long sawCmgsAt = 0;
  int messageRef = -1;
  bool submitted = false;
  bool sawCmsError = false;
  while (millis() - start < 12000) {
    while (modemSerial.available()) {
      char c = modemSerial.read();
      response += c;
    }
    int cmgsIdx = response.indexOf("+CMGS:");
    if (cmgsIdx != -1) {
      if (sawCmgsAt == 0) {
        sawCmgsAt = millis();
        int p = cmgsIdx + 6;
        while (p < (int)response.length() && (response.charAt(p) == ' ' || response.charAt(p) == '\t')) p++;
        messageRef = response.substring(p).toInt();
      }
      if (response.indexOf("OK") != -1) {
        submitted = true;
        break;
      }
      if (response.indexOf("+CMS ERROR") != -1) {
        // +CMGS:N followed by +CMS ERROR is a FAILED send on A7670/Smart.
        // Earlier firmware treated this as success ("CMS quirk") — that stopped
        // real handset delivery after the new LILYGO flash.
        sawCmsError = true;
        submitted = false;
        break;
      }
      if (millis() - sawCmgsAt > 1500) {
        submitted = true;
        break;
      }
    } else if (response.indexOf("+CMS ERROR") != -1 ||
               (response.indexOf("ERROR") != -1 && response.indexOf("OK") == -1)) {
      Serial.printf("[SMS] Modem reported an SMS error: %s\n", response.c_str());
      abortPendingSmsPrompt();
      return SMS_OUTCOME_FAIL;
    }
    delay(15);
  }

  if (sawCmsError) {
    Serial.printf("[SMS] Modem reported +CMS ERROR after +CMGS:%d — treating as FAIL and will retry.\n",
                  messageRef);
    abortPendingSmsPrompt();
    lastSmsOutcome = SMS_OUTCOME_FAIL;
    return SMS_OUTCOME_FAIL;
  }

  if (!submitted) {
    Serial.printf("[SMS] Modem reported an SMS error (CMGS timeout): %s\n", response.c_str());
    abortPendingSmsPrompt();
    return SMS_OUTCOME_FAIL;
  }

  // Submission != delivery. Do not claim the handset received the SMS here.
  Serial.printf("[SMS] Modem accepted SMS submission (+CMGS:%d).\n", messageRef);
  Serial.println("[SMS] Note: +CMGS/OK is carrier accept — not handset delivery proof.");
  lastSmsOutcome = SMS_OUTCOME_SUBMITTED;
  return SMS_OUTCOME_SUBMITTED;
}

bool sendSMSViaModemWithFallbacks(const String& recipientIntl, const String& message, bool primed) {
  // Smart/TNT on LTE-only often rejects CS SMS (+CMGS then +CMS ERROR). Try CS
  // first, then PS/IMS SMS (CGSMS=2/3), with +63 and local 09 formats.
  String destLocal = formatPhoneNumberLocalPH(recipientIntl);
  const int domains[] = {1, 0, 2, 3};  // CS pref, CS only, PS pref, PS only
  const char* domainNames[] = {"CS-pref", "CS-only", "PS-pref", "PS-only"};

  for (int d = 0; d < 4; d++) {
    const bool usePrimed = (d == 0) ? primed : false;
    Serial.printf("[SMS] Send +63 %s -> %s\n",
                  domainNames[d], maskPhoneForLog(recipientIntl).c_str());
    SmsOutcome outcome =
        sendSMSViaModem(recipientIntl, message, domains[d], usePrimed);
    if (outcome == SMS_OUTCOME_SUBMITTED || outcome == SMS_OUTCOME_DELIVERED) {
      lastSmsOutcome = outcome;
      return true;
    }
    delay(350);
    flushModemBuffer();
    Serial.printf("[SMS] Retry 09 %s -> %s\n",
                  domainNames[d], maskPhoneForLog(destLocal).c_str());
    outcome = sendSMSViaModem(destLocal, message, domains[d], false);
    if (outcome == SMS_OUTCOME_SUBMITTED || outcome == SMS_OUTCOME_DELIVERED) {
      lastSmsOutcome = outcome;
      return true;
    }
    delay(350);
    flushModemBuffer();
  }
  lastSmsOutcome = SMS_OUTCOME_FAIL;
  return false;
}

// Emergency SMS: clear alert + optional validated coords/Maps, kept in ONE GSM-7 segment.
// Long multi-part bodies (~200+ chars) previously caused silent non-delivery on PH CS SMS.
bool sendSMSAlert(double lat, double lon, const String& triggerType) {
  static uint32_t sosEventSeq = 0;
  const uint32_t sosEventId = ++sosEventSeq;
  Serial.printf("\n[SMS][STAGE1] Emergency SMS dispatch eventId=%lu device=%s trigger=%s\n",
                (unsigned long)sosEventId, DEVICE_ID, triggerType.c_str());

  // HELP/SOS only — never send routine GPS/location-update SMS to guardians.
  if (triggerType.endsWith("_update")) {
    Serial.println("[SMS] Skipping location-update SMS (HELP/SOS only).");
    return false;
  }

  // Modem must be awake and SIM ready after I2S pause (voice HELP shares DTR/RI).
  ensureModemResponsive("before emergency SMS");
  Serial.printf("[SMS][STAGE2] Recipients source: primary=%s csv=%s cfgVer=%ld\n",
                dynamicParentPhone.length() ? maskPhoneForLog(dynamicParentPhone).c_str() : "(empty)",
                dynamicGuardianPhonesCsv.length() ? "(set)" : "(empty)",
                dynamicConfigVersion);
  if (!ensureSimReadyForSms()) {
    lastSmsSubmissionStatus = "failed_sim_not_ready";
    Serial.printf("[SMS][STAGE5] eventId=%lu RESULT=FAIL reason=sim_not_ready\n",
                  (unsigned long)sosEventId);
    return false;
  }
  // Re-apply text-mode SMS params after I2S pin reclaim — blank AT responses otherwise.
  setupSMS();
  ensureCellularRegisteredForSms(45000UL);
  {
    String reg;
    sendATCommand("AT+CREG?", reg, 1500);
    Serial.printf("[SMS][STAGE3] Network CREG: %s\n", reg.length() ? reg.c_str() : "<empty>");
    sendATCommand("AT+CSQ", reg, 1500);
    Serial.printf("[SMS][STAGE3] Signal CSQ: %s\n", reg.length() ? reg.c_str() : "<empty>");
  }

  // If RAM cache is empty, try one quick Firestore pull before giving up.
  if (dynamicParentPhone.length() == 0 && dynamicGuardianPhonesCsv.length() == 0) {
    Serial.println("[SMS][STAGE2] No cached SOS recipients — fetching device config once...");
    fetchDeviceConfig();
  }

  String recipients[12];
  int recipientCount = collectConfiguredSmsRecipients(recipients, 12);

  if (recipientCount == 0) {
    Serial.println("[SMS][STAGE2] No guardian numbers — SMS not sent.");
    Serial.println("[SMS] Fix: Parent App → Devices → SOS SMS → Save primary number,");
    Serial.println("[SMS] then wait for device online / config sync, or Serial: CFGSYNC");
    lastSmsSubmissionStatus = "failed_no_recipients";
    Serial.printf("[SMS][STAGE5] eventId=%lu RESULT=FAIL reason=no_recipients\n",
                  (unsigned long)sosEventId);
    return false;
  }
  Serial.printf("[SMS][STAGE2] eventId=%lu will submit to %d recipient(s)\n",
                (unsigned long)sosEventId, recipientCount);

  // Use fetched lat/lon only — never fabricate coords or Manila placeholders.
  double smsLat = lat;
  double smsLon = lon;
  if (!isValidLatLon(smsLat, smsLon) && isValidLatLon(globalCurrentLat, globalCurrentLon)) {
    smsLat = globalCurrentLat;
    smsLon = globalCurrentLon;
  } else if (!isValidLatLon(smsLat, smsLon) && isValidLatLon(globalLbsLat, globalLbsLon)) {
    smsLat = globalLbsLat;
    smsLon = globalLbsLon;
  }
  Serial.printf("[SMS] Coords in: lat=%.6f lon=%.6f source=%s\n",
                smsLat, smsLon,
                globalLocationSource.length() ? globalLocationSource.c_str() : "none");

  // Short GSM-7 body only. Maps URLs caused +CMGS then +CMS ERROR on Smart/TNT
  // LTE (A7670E-FASE) — guardians open location in the Safewalk app alert instead.
  String childName = (dynamicStudentName.length() > 0) ? dynamicStudentName : "Child";
  if (childName.length() > 12) childName = childName.substring(0, 12);
  String shortMsg = "HELP! ";
  shortMsg += childName;
  shortMsg += ". Check Safewalk app.";
  if (isValidLatLon(smsLat, smsLon)) {
    shortMsg += " ";
    shortMsg += String(smsLat, 5);
    shortMsg += ",";
    shortMsg += String(smsLon, 5);
  }
  if (shortMsg.length() > 160) shortMsg = shortMsg.substring(0, 160);

  Serial.printf("[SOS] Configured recipients: %d\n", recipientCount);
  Serial.printf("[SMS] Msg (%u chars): %s\n", (unsigned)shortMsg.length(), shortMsg.c_str());

  bool anySuccess = false;
  for (int r = 0; r < recipientCount; r++) {
    const char* role = (r == 0) ? "primary" : "secondary";
    Serial.printf("[SMS][STAGE4] eventId=%lu %s %d/%d %s\n",
                  (unsigned long)sosEventId, role, r + 1, recipientCount,
                  maskPhoneForLog(recipients[r]).c_str());
    const bool primed = false;
    bool ok = sendSMSViaModemWithFallbacks(recipients[r], shortMsg, primed);
    if (ok) {
      anySuccess = true;
      Serial.printf("[SMS] %s submission result: SUBMITTED_TO_CARRIER\n", role);
      Serial.printf("[SMS][STAGE5] eventId=%lu %s RESULT=SUBMITTED_TO_CARRIER (not handset delivery proof)\n",
                    (unsigned long)sosEventId, role);
    } else {
      Serial.printf("[SMS] %s submission result: FAIL\n", role);
      Serial.printf("[SMS][STAGE5] eventId=%lu %s RESULT=FAIL modem_rejected_or_timeout\n",
                    (unsigned long)sosEventId, role);
      logSmsDiagnostics();
    }
    if (r + 1 < recipientCount) {
      delay(400);
      flushModemBuffer();
    }
  }

  lastSmsSubmissionStatus = anySuccess ? "submitted_unconfirmed" : "failed";
  if (anySuccess) {
    Serial.println("[SMS] Emergency SMS submission finished (await carrier/handset delivery).");
  } else {
    Serial.println("[SMS] Emergency SMS failed for all guardians.");
  }
  return anySuccess;
}

// One-shot SMS test using configured Firestore recipients — no GPS/Firestore SOS alert.
bool runManualSmsTest(int recipientIndex) {
  Serial.println("\n[SMS] ===== MANUAL TESTSMS (single send, no full SOS) =====");
  claimModemBusFromI2S("TESTSMS");

  if (!ensureModemResponsive("TESTSMS")) {
    Serial.println("[SMS] TESTSMS aborted: modem unresponsive.");
    recoverMicrophoneListening();
    return false;
  }

  // Prefer cached recipients for TESTSMS — do not burn registration wait on HTTP.
  if (dynamicParentPhone.length() == 0 && dynamicGuardianPhonesCsv.length() == 0) {
    fetchDeviceConfig();
  }

  if (!ensureSimReadyForSms()) {
    Serial.println("[SMS] TESTSMS aborted: SIM not READY.");
    recoverMicrophoneListening();
    return false;
  }
  setupSMS();
  ensureCellularRegisteredForSms(45000UL);

  String recipients[12];
  int recipientCount = collectConfiguredSmsRecipients(recipients, 12);
  if (recipientCount == 0) {
    Serial.println("[SMS] TESTSMS: no configured guardian numbers in RAM/Firestore.");
    recoverMicrophoneListening();
    return false;
  }

  if (recipientIndex < 1 || recipientIndex > recipientCount) {
    recipientIndex = 1;
  }
  String dest = recipients[recipientIndex - 1];
  Serial.printf("[SMS] TESTSMS target #%d/%d: %s\n",
                recipientIndex, recipientCount, maskPhoneForLog(dest).c_str());

  String msg = "Safewalk SMS test. Reply OK if received.";
  bool ok = sendSMSViaModemWithFallbacks(dest, msg);
  if (ok && lastSmsOutcome == SMS_OUTCOME_DELIVERED) {
    Serial.println("[SMS] TESTSMS result: DELIVERED");
  } else if (ok) {
    Serial.println("[SMS] TESTSMS result: SUBMITTED (delivery unconfirmed)");
  } else {
    Serial.println("[SMS] TESTSMS result: FAILED");
  }

  recoverMicrophoneListening();
  Serial.println("[SMS] ===== TESTSMS done =====\n");
  return ok;
}

// Monitors modem serial UART stream for unsolicited result codes (URCs), such as incoming SMS (+CMTI)
void checkIncomingModemData() {
  static String modemLineBuffer = "";
  while (modemSerial.available()) {
    char c = modemSerial.read();
    Serial.write(c); // Echo to debug console
    if (c == '\n') {
      modemLineBuffer.trim();
      if (modemLineBuffer.startsWith("+CMTI:")) {
        // e.g. +CMTI: "SM",1
        int commaIdx = modemLineBuffer.indexOf(",");
        if (commaIdx != -1) {
          int smsIndex = modemLineBuffer.substring(commaIdx + 1).toInt();
          if (smsIndex > 0) {
            handleIncomingSMS(smsIndex);
          }
        }
      } else if (modemLineBuffer.startsWith("+CDS:")) {
        Serial.printf("[SMS] Unsolicited delivery report: %s\n", modemLineBuffer.c_str());
      } else if (modemLineBuffer.startsWith("+CDSI:")) {
        Serial.printf("[SMS] Delivery report stored indicator: %s\n", modemLineBuffer.c_str());
      }
      modemLineBuffer = "";
    } else if (c != '\r') {
      if (modemLineBuffer.length() < 128) {
        modemLineBuffer += c;
      }
    }
  }
}

// Reads incoming SMS, processes parent location queries (LOC/HELP/STATUS), and replies with coordinates
void handleIncomingSMS(int smsIndex) {
  Serial.printf("\n[SMS] Handling incoming SMS notification at SIM memory index %d...\n", smsIndex);
  String response;
  
  // Ensure text mode is active
  sendATCommand("AT+CMGF=1", response, 1000);
  
  // Read message at SIM index
  String readCmd = "AT+CMGR=" + String(smsIndex);
  if (!sendATCommand(readCmd, response, 3000)) {
    Serial.printf("[SMS] Failed to read SMS index %d.\n", smsIndex);
    return;
  }

  // Parse sender phone number from +CMGR header:
  // e.g. +CMGR: "REC UNREAD","+639568165326",,"26/10/19,21:55:00+32"
  int firstQuote = response.indexOf("\",\"");
  String senderPhone = "";
  if (firstQuote != -1) {
    int secondQuote = response.indexOf("\"", firstQuote + 3);
    if (secondQuote != -1) {
      senderPhone = response.substring(firstQuote + 3, secondQuote);
    }
  }

  String upperResponse = response;
  upperResponse.toUpperCase();

  Serial.printf("[SMS] Incoming SMS from: %s\n", senderPhone.c_str());

  // Check if sender requested child location or status
  if (upperResponse.indexOf("LOC") != -1 || 
      upperResponse.indexOf("LOCATION") != -1 || 
      upperResponse.indexOf("WHERE") != -1 || 
      upperResponse.indexOf("STATUS") != -1 || 
      upperResponse.indexOf("HELP") != -1 || 
      upperResponse.indexOf("COORDINATES") != -1) {

    Serial.println("[SMS] Location query keyword recognized! Acquiring GPS coordinates...");
    double lat = 0.0;
    double lon = 0.0;
    getGPSLocation(lat, lon);

    String childName = (dynamicStudentName.length() > 0) ? dynamicStudentName : "Child";
    String reply = "[SAFEWALK STATUS]\n";
    reply += childName + " Location:\n";
    if (isValidLatLon(lat, lon)) {
      reply += String(lat, 6) + "," + String(lon, 6) + " (" + globalLocationSource + ")\n";
      reply += "https://www.google.com/maps?q=" + String(lat, 6) + "," + String(lon, 6);
    } else {
      reply += "Location unavailable";
    }

    String destination = senderPhone.length() > 0 ? senderPhone : dynamicParentPhone;
    destination = formatPhoneNumberForSMS(destination);
    if (destination.length() < 7) {
      Serial.println("[SMS] WARNING: No Firestore parent number to reply to. Status SMS skipped.");
    } else {
      Serial.printf("[SMS] Replying to %s with coordinates (%d chars)...\n",
                    maskPhoneForLog(destination).c_str(), reply.length());
      sendSMSViaModemWithFallbacks(destination, reply);
    }
  }

  // Delete message from SIM card storage to prevent memory overflow (SIM holds ~25-30 messages)
  String deleteCmd = "AT+CMGD=" + String(smsIndex);
  sendATCommand(deleteCmd, response, 2000);
  Serial.printf("[SMS] Cleared SIM storage slot %d.\n", smsIndex);
}

// Parses a simple string field from a Firestore JSON response
String parseJsonStringField(const String& json, const String& fieldName) {
  int fieldIndex = json.indexOf("\"" + fieldName + "\"");
  if (fieldIndex == -1) return "";
  
  // Look for "stringValue" after the field name
  int stringValueIndex = json.indexOf("\"stringValue\"", fieldIndex);
  if (stringValueIndex == -1) return "";
  
  // Find the colon after "stringValue"
  int colonIndex = json.indexOf(":", stringValueIndex);
  if (colonIndex == -1) return "";
  
  // Find the opening quote of the value
  int openQuoteIndex = json.indexOf("\"", colonIndex);
  if (openQuoteIndex == -1) return "";
  
  // Find the closing quote of the value
  int closeQuoteIndex = json.indexOf("\"", openQuoteIndex + 1);
  if (closeQuoteIndex == -1) return "";
  
  return json.substring(openQuoteIndex + 1, closeQuoteIndex);
}

// Parses a numeric double field from a Firestore JSON response
double parseJsonDoubleField(const String& json, const String& fieldName) {
  int fieldIndex = json.indexOf("\"" + fieldName + "\"");
  if (fieldIndex == -1) return 0.0;

  // Search for doubleValue or integerValue
  int valIdx = json.indexOf("Value\":", fieldIndex);
  if (valIdx != -1 && valIdx - fieldIndex < 50) {
    int start = valIdx + 7;
    while (start < json.length() && (json.charAt(start) == ' ' || json.charAt(start) == '\"')) {
      start++;
    }
    int end = start;
    while (end < json.length() && (isDigit(json.charAt(end)) || json.charAt(end) == '.' || json.charAt(end) == '-')) {
      end++;
    }
    if (end > start) {
      return json.substring(start, end).toDouble();
    }
  }

  // Also check plain "fieldName": 12.34
  int colon = json.indexOf(":", fieldIndex);
  if (colon != -1 && colon - fieldIndex < 30) {
    int start = colon + 1;
    while (start < json.length() && (json.charAt(start) == ' ' || json.charAt(start) == '\"')) {
      start++;
    }
    int end = start;
    while (end < json.length() && (isDigit(json.charAt(end)) || json.charAt(end) == '.' || json.charAt(end) == '-')) {
      end++;
    }
    if (end > start) {
      return json.substring(start, end).toDouble();
    }
  }
  return 0.0;
}

long parseJsonIntegerField(const String& json, const String& fieldName) {
  // Exact key match — avoid matching longer names that contain fieldName.
  const String key = "\"" + fieldName + "\"";
  int fieldIndex = -1;
  int searchFrom = 0;
  while (searchFrom < (int)json.length()) {
    int found = json.indexOf(key, searchFrom);
    if (found == -1) break;
    // Require a non-letter before the opening quote (or start) so we do not
    // latch onto suffixes inside longer keys.
    const char prev = (found > 0) ? json.charAt(found - 1) : '\0';
    const bool prevOk = (found == 0) ||
        !((prev >= 'a' && prev <= 'z') || (prev >= 'A' && prev <= 'Z') ||
          (prev >= '0' && prev <= '9') || prev == '_');
    if (prevOk) {
      fieldIndex = found;
      break;
    }
    searchFrom = found + 1;
  }
  if (fieldIndex == -1) return 0;

  const int windowEnd = min((int)json.length(), fieldIndex + (int)key.length() + 96);
  const String window = json.substring(fieldIndex, windowEnd);
  int valIdx = window.indexOf("integerValue");
  if (valIdx == -1) valIdx = window.indexOf("Value\"");
  if (valIdx == -1) return 0;
  int start = window.indexOf(':', valIdx);
  if (start == -1) return 0;
  start++;
  while (start < (int)window.length() &&
         (window.charAt(start) == ' ' || window.charAt(start) == '\"')) {
    start++;
  }
  int end = start;
  while (end < (int)window.length() &&
         (isDigit(window.charAt(end)) || window.charAt(end) == '-')) {
    end++;
  }
  if (end > start) return window.substring(start, end).toInt();
  return 0;
}

// Returns the stringValue, or every stringValue inside an arrayValue, for one Firestore field.
// Accepts a CSV string or a list such as guardianPhones / additionalGuardians.
String parseFirestorePhoneList(const String& json, const String& fieldName) {
  String key = "\"" + fieldName + "\"";
  int keyIndex = -1;
  int searchFrom = 0;
  while (searchFrom < json.length()) {
    int found = json.indexOf(key, searchFrom);
    if (found == -1) break;
    int after = found + key.length();
    while (after < json.length() && (json.charAt(after) == ' ' || json.charAt(after) == '\r' || json.charAt(after) == '\n' || json.charAt(after) == '\t')) {
      after++;
    }
    if (after < json.length() && json.charAt(after) == ':') {
      keyIndex = found;
      break;
    }
    searchFrom = found + key.length();
  }
  if (keyIndex == -1) return "";
  int openBrace = json.indexOf("{", keyIndex);
  if (openBrace == -1) return "";

  int depth = 0;
  bool inString = false;
  int endBrace = -1;
  for (int i = openBrace; i < json.length(); i++) {
    char c = json.charAt(i);
    if (c == '\\' && inString) {
      i++;
      continue;
    }
    if (c == '"') {
      inString = !inString;
      continue;
    }
    if (inString) continue;
    if (c == '{') depth++;
    else if (c == '}') {
      depth--;
      if (depth == 0) {
        endBrace = i;
        break;
      }
    }
  }
  if (endBrace == -1) return "";
  String region = json.substring(openBrace, endBrace + 1);

  String csv = "";
  int search = 0;
  while (search < region.length()) {
    int marker = region.indexOf("\"stringValue\"", search);
    if (marker == -1) break;
    int colon = region.indexOf(":", marker);
    if (colon == -1) break;
    int openQuote = region.indexOf("\"", colon);
    if (openQuote == -1) break;
    int closeQuote = region.indexOf("\"", openQuote + 1);
    if (closeQuote == -1) break;
    String value = region.substring(openQuote + 1, closeQuote);
    value.trim();
    if (value.length() > 0) {
      if (csv.length() > 0) csv += ",";
      csv += value;
    }
    search = closeQuote + 1;
  }
  return csv;
}

String resolveGuardianPhonesCsv(const String& httpData) {
  // SOS recipients only — do NOT merge legacy guardianPhones / additionalGuardians
  // arrays (they often hold stale or device-SIM numbers).
  String csv = parseFirestorePhoneList(httpData, "guardianPhonesCsv");
  csv.trim();
  return csv;
}

// Automatically creates/registers devices/safewalk_device_001 if it doesn't exist in Firestore (404 fix)
bool autoRegisterDeviceInFirestore() {
  Serial.println("[CONFIG] Auto-registering safewalk_device_001 in Firestore...");
  String response;
  flushModemBuffer();

  String rfcTimestamp = getNetworkTimeRFC3339();
  String jsonBody = "{\"fields\":{";
  jsonBody += "\"deviceId\":{\"stringValue\":\"" + String(DEVICE_ID) + "\"},";
  jsonBody += "\"deviceName\":{\"stringValue\":\"" + String(DEVICE_NAME) + "\"},";
  jsonBody += "\"status\":{\"stringValue\":\"online\"},";
  jsonBody += "\"updatedAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"}";
  jsonBody += "}}";

  String url = "https://firestore.googleapis.com/v1/projects/";
  url += FIREBASE_PROJECT_ID;
  url += "/databases/%28default%29/documents/devices/";
  url += DEVICE_ID;
  url += "?key=";
  url += FIREBASE_API_KEY;

  sendATCommand("AT+HTTPTERM", response, 2000);
  sendATCommand("AT+CSSLCFG=\"authmode\",0,0", response, 2000);
  sendATCommand("AT+CSSLCFG=\"sslversion\",0,4", response, 2000);
  sendATCommand("AT+CSSLCFG=\"ignorelocaltime\",0,1", response, 2000);
  sendATCommand("AT+CSSLCFG=\"enableSNI\",0,1", response, 2000);

  if (!sendATCommand("AT+HTTPINIT", response, 3000)) return false;
  sendATCommand("AT+HTTPSSL=1", response, 2000);
  sendATCommand("AT+HTTPPARA=\"CID\",1", response, 2000);
  sendATCommand("AT+HTTPPARA=\"SSLCFG\",0", response, 2000);
  sendATCommand("AT+HTTPPARA=\"URL\",\"" + url + "\"", response, 2000);
  sendATCommand("AT+HTTPPARA=\"CONTENT\",\"application/json\"", response, 2000);

  modemSerial.println("AT+HTTPDATA=" + String(jsonBody.length()) + ",10000");
  delay(200);
  modemSerial.print(jsonBody);
  delay(500);

  // A7670: 5 = PATCH (2 is HEAD).
  modemSerial.println("AT+HTTPACTION=5");
  delay(2000);
  sendATCommand("AT+HTTPTERM", response, 2000);
  Serial.println("[CONFIG] Auto-registration uploaded to Firestore.");
  return true;
}

// Queries cellular network time (AT+CCLK?) and formats it as an ISO 8601/RFC 3339 timestamp
String getNetworkTimeRFC3339() {
  String response;
  if (sendATCommand("AT+CCLK?", response, 1000)) {
    // Response looks like: +CCLK: "26/07/08,13:58:30+32"
    int firstQuote = response.indexOf("\"");
    int lastQuote = response.lastIndexOf("\"");
    if (firstQuote != -1 && lastQuote != -1 && lastQuote > firstQuote) {
      String cclk = response.substring(firstQuote + 1, lastQuote);
      if (cclk.length() >= 17) {
        String yy = cclk.substring(0, 2);
        String mm = cclk.substring(3, 5);
        String dd = cclk.substring(6, 8);
        String hh = cclk.substring(9, 11);
        String min = cclk.substring(12, 14);
        String ss = cclk.substring(15, 17);
        
        // Modem CCLK often lags a year (e.g. 25/xx while real year is 2026).
        // Stale years make Parent App lastSeen look ancient → permanent Offline.
        int yVal = yy.toInt();
        int fullY = 2000 + yVal;
        if (yVal < 0 || yVal > 99) fullY = 2026;
        if (fullY < 2026) fullY = 2026; // clamp outdated network clocks
        if (fullY > 2035) fullY = 2026;
        String fullYear = String(fullY);
        
        // Build ISO 8601 string: YYYY-mm-ddThh:mm:ss
        String iso = fullYear + "-" + mm + "-" + dd + "T" + hh + ":" + min + ":" + ss;
        
        // Check if there is offset (e.g. +32 or -04)
        if (cclk.length() > 17) {
          char tzSign = cclk.charAt(17);
          if (tzSign == '+' || tzSign == '-') {
            String tzVal = cclk.substring(18);
            int quarters = tzVal.toInt();
            int hours = quarters / 4;
            int mins = (quarters % 4) * 15;
            char tzBuf[10];
            snprintf(tzBuf, sizeof(tzBuf), "%c%02d:%02d", tzSign, hours, mins);
            iso += String(tzBuf);
          } else {
            iso += "+08:00";
          }
        } else {
          iso += "+08:00";
        }
        return iso;
      }
    }
  }
  return "2026-09-17T09:00:00+08:00"; // Fallback to current Philippine timestamp
}

// Dynamically queries Firestore to fetch the student/parent linking config associated with this deviceId
bool fetchDeviceConfig(bool forceApply) {
  Serial.println("[CONFIG] Fetching device registration config from Firestore...");
  String response;

  if (!ensureAppNetwork()) {
    Serial.println("[CONFIG] Configuration retrieval failed — packet data unavailable.");
    Serial.printf("[CONFIG] Cached recipients still in RAM: parent=%s guardians=%s\n",
                  dynamicParentPhone.length() ? "(set)" : "(empty)",
                  dynamicGuardianPhonesCsv.length() ? "(set)" : "(empty)");
    Serial.println("[CONFIG] Keeping last verified configuration.");
    Serial.println("[CONFIG] Synchronization status: OFFLINE");
    reportSosSyncStatus("OFFLINE");
    return false;
  }

  // Parentheses in "(default)" make the A7670 reject AT+HTTPPARA. Percent-encoding is valid for this API.
  String url = "https://firestore.googleapis.com/v1/projects/";
  url += FIREBASE_PROJECT_ID;
  url += "/databases/%28default%29/documents/devices/";
  url += DEVICE_ID;
  url += "?key=";
  url += FIREBASE_API_KEY;

  for (int attempt = 1; attempt <= 2; attempt++) {
    flushModemBuffer();
    sendATCommand("AT+HTTPTERM", response, 3000);
    delay(300);

    sendATCommand("AT+CSSLCFG=\"authmode\",0,0", response, 3000);
    sendATCommand("AT+CSSLCFG=\"sslversion\",0,4", response, 3000);
    sendATCommand("AT+CSSLCFG=\"ignorelocaltime\",0,1", response, 3000);
    sendATCommand("AT+CSSLCFG=\"enableSNI\",0,1", response, 3000);

    if (!sendATCommand("AT+HTTPINIT", response, 5000)) {
      Serial.println("[MODEM] HTTP initialization failed");
      if (response.length() == 0) {
        Serial.println("[MODEM] Reason: empty response / timeout on AT+HTTPINIT");
      } else {
        Serial.printf("[MODEM] Reason: %s\n", response.c_str());
      }
      // Stale HTTP session or PDP flap — term, re-open data, retry.
      sendATCommand("AT+HTTPTERM", response, 2000);
      ensureAppNetwork();
      continue;
    }
    Serial.println("[CONFIG] AT+HTTPINIT OK");

    sendATCommand("AT+HTTPSSL=1", response, 3000);
    // CID optional — CID ERROR is common with NETOPEN and previously caused 706.
    if (!sendATCommand("AT+HTTPPARA=\"CID\",1", response, 3000)) {
      if (!sendATCommand("AT+HTTPPARA=\"CID\",0", response, 3000)) {
        Serial.println("[CONFIG] CID skipped — continuing with URL/SSL only");
      }
    }
    sendATCommand("AT+HTTPPARA=\"SSLCFG\",0", response, 3000);

    if (!sendATCommand("AT+HTTPPARA=\"URL\",\"" + url + "\"", response, 5000)) {
      Serial.println("[CONFIG] Modem rejected Firestore URL: " + response);
      sendATCommand("AT+HTTPTERM", response, 2000);
      continue;
    }

    modemSerial.println("AT+HTTPACTION=0");

    int responseCode = -1;
    int dataSize = 0;
    bool gotAction = waitHttpActionResult(0, responseCode, dataSize, 45000UL);

    if (!gotAction || responseCode != 200 || dataSize <= 0) {
      Serial.printf("[CONFIG] Configuration retrieval failed (attempt %d).\n", attempt);
      Serial.printf("[CONFIG] HTTP status: %d size=%d\n", responseCode, dataSize);
      Serial.println("[CONFIG] Keeping last verified configuration.");
      sendATCommand("AT+HTTPTERM", response, 3000);
      if (responseCode == 404) {
        autoRegisterDeviceInFirestore();
        reportSosSyncStatus("FAILED");
        return false;
      }
      continue;
    }

    modemSerial.println("AT+HTTPREAD=0," + String(dataSize));

    unsigned long start = millis();
    String httpData = "";
    while (millis() - start < 12000) {
      while (modemSerial.available()) {
        char c = modemSerial.read();
        httpData += c;
      }
      int readIdx = httpData.indexOf("+HTTPREAD:");
      if (readIdx != -1) {
        int payloadStart = httpData.indexOf('\n', readIdx);
        if (payloadStart != -1 && (httpData.length() - (payloadStart + 1)) >= dataSize) {
          break;
        }
      }
      if (httpData.indexOf("+CME ERROR") != -1 || httpData.indexOf("\r\nERROR") != -1) break;
      delay(20);
    }

    int payloadIdx = httpData.indexOf("+HTTPREAD:");
    if (payloadIdx != -1) {
      int payloadStart = httpData.indexOf('\n', payloadIdx);
      if (payloadStart != -1 && (httpData.length() - (payloadStart + 1)) < dataSize) {
        Serial.printf("[CONFIG] Firestore body was cut off (%d of %d bytes). Retrying.\n",
                      httpData.length() - (payloadStart + 1), dataSize);
        sendATCommand("AT+HTTPTERM", response, 3000);
        continue;
      }
    }

    sendATCommand("AT+HTTPTERM", response, 3000);

    String docDeviceId = parseJsonStringField(httpData, "deviceId");
    if (docDeviceId.length() > 0 && docDeviceId != String(DEVICE_ID)) {
      Serial.printf("[CONFIG] Device ID mismatch remote=%s local=%s — rejecting.\n",
                    docDeviceId.c_str(), DEVICE_ID);
      reportSosSyncStatus("FAILED");
      return false;
    }

    String parsedParentUid = parseJsonStringField(httpData, "parentUid");
    // SOS form fields ONLY — never parentPhone / phoneNumber (account or device SIM).
    String parsedParentPhone = parseFirestorePhoneList(httpData, "primaryEmergencyMobile");
    if (parsedParentPhone.length() == 0) {
      parsedParentPhone = parseFirestorePhoneList(httpData, "parentPhoneNumber");
    }
    if (parsedParentPhone.length() == 0) {
      parsedParentPhone = parseFirestorePhoneList(httpData, "guardianMobileNumber");
    }
    String parsedSecondary =
        parseFirestorePhoneList(httpData, "secondaryEmergencyMobile");
    if (parsedSecondary.length() == 0) {
      parsedSecondary =
          parseFirestorePhoneList(httpData, "secondaryGuardianMobileNumber");
    }
    // If secondary fields are present but empty, keep secondary cleared (removal).
    // Do not fall back to stale multi-number guardianPhonesCsv when SOS fields exist.
    bool sawSosPrimary = httpData.indexOf("\"parentPhoneNumber\"") != -1 ||
        httpData.indexOf("\"primaryEmergencyMobile\"") != -1 ||
        httpData.indexOf("\"guardianMobileNumber\"") != -1;
    bool sawSosSecondary = httpData.indexOf("\"secondaryEmergencyMobile\"") != -1 ||
        httpData.indexOf("\"secondaryGuardianMobileNumber\"") != -1;
    if (!sawSosPrimary && !sawSosSecondary && parsedParentPhone.length() == 0) {
      String csvFallback = resolveGuardianPhonesCsv(httpData);
      if (csvFallback.length() > 0) {
        int comma = csvFallback.indexOf(',');
        if (comma == -1) {
          parsedParentPhone = csvFallback;
        } else {
          parsedParentPhone = csvFallback.substring(0, comma);
          parsedSecondary = csvFallback.substring(comma + 1);
        }
      }
    }

    String parsedStudentUid = parseJsonStringField(httpData, "studentUid");
    String parsedStudentName = parseJsonStringField(httpData, "studentName");
    if (parsedStudentName.length() == 0) {
      parsedStudentName = parseJsonStringField(httpData, "childName");
    }
    String parsedDeviceName = parseJsonStringField(httpData, "deviceName");
    if (parsedStudentUid.length() > 0) dynamicStudentUid = parsedStudentUid;
    if (parsedStudentName.length() > 0) dynamicStudentName = parsedStudentName;
    if (parsedDeviceName.length() > 0) dynamicDeviceNickname = parsedDeviceName;

    String parsedPhone = parseJsonStringField(httpData, "phoneNumber");
    if (parsedPhone.length() > 0) devicePhoneNumber = parsedPhone;

    double storedLat = parseJsonDoubleField(httpData, "latitude");
    double storedLon = parseJsonDoubleField(httpData, "longitude");
    if ((storedLat == 0.0 || storedLon == 0.0) && httpData.indexOf("\"geoPointValue\"") != -1) {
      int geoIdx = httpData.indexOf("\"geoPointValue\"");
      int latIdx = httpData.indexOf("\"latitude\"", geoIdx);
      int lonIdx = httpData.indexOf("\"longitude\"", geoIdx);
      if (latIdx != -1 && lonIdx != -1) {
        int latCol = httpData.indexOf(":", latIdx);
        int lonCol = httpData.indexOf(":", lonIdx);
        if (latCol != -1 && lonCol != -1) {
          storedLat = httpData.substring(latCol + 1, httpData.indexOf(",", latCol)).toDouble();
          storedLon = httpData.substring(lonCol + 1, httpData.indexOf("}", lonCol)).toDouble();
        }
      }
    }
    if (!globalHasGPSFix && !isValidLatLon(globalCurrentLat, globalCurrentLon) &&
        isValidLatLon(storedLat, storedLon)) {
      globalCurrentLat = storedLat;
      globalCurrentLon = storedLon;
      if (globalLocationSource.length() == 0 || globalLocationSource == "none") {
        globalLocationSource = "last_known";
      }
      Serial.printf("[CONFIG] Stored fallback location loaded from Firestore: Lat: %.6f, Lon: %.6f\n",
                    storedLat, storedLon);
    }

    long parsedVersion = parseJsonIntegerField(httpData, "configurationVersion");
    Serial.printf("[CONFIG] Device ID: %s\n", DEVICE_ID);
    Serial.printf("[CONFIG] Remote version: %ld\n", parsedVersion);
    Serial.printf("[CONFIG] Local version: %ld\n", dynamicConfigVersion);
    if (parsedVersion <= 0) {
      Serial.println("[CONFIG] WARNING: configurationVersion missing/unparsed in Firestore body.");
    }
    const bool applied = applySosConfigAtomic(
        parsedVersion, parsedParentPhone, parsedSecondary, parsedParentUid, forceApply);
    if (!applied) {
      Serial.println("[CONFIG] Configuration application failed — last verified recipients kept.");
    }
    return applied;
  }

  Serial.println("[CONFIG] Configuration retrieval failed after retries.");
  Serial.println("[CONFIG] Keeping last verified configuration.");
  Serial.println("[CONFIG] Synchronization status: FAILED");
  reportSosSyncStatus("FAILED");
  return false;
}
// Queries the SIM card's IMSI (Mobile Country + Mobile Network Code) and dynamically resolves the APN.
// This allows plug-and-play across different carriers (Globe, Smart, TNT, Dito) without re-coding.
String detectAPN() {
  Serial.println("[NETWORK] Detecting SIM card IMSI to resolve APN...");
  String response;
  if (sendATCommand("AT+CIMI", response, 2000)) {
    // response contains the 15-digit IMSI number
    response.trim();
    
    // Extract the numerical digits of IMSI
    int firstDigitIdx = -1;
    for (int i = 0; i < response.length(); i++) {
      if (isDigit(response.charAt(i))) {
        firstDigitIdx = i;
        break;
      }
    }
    
    if (firstDigitIdx != -1) {
      String imsi = response.substring(firstDigitIdx);
      Serial.println("[NETWORK] IMSI: " + imsi);
      
      // Philippine Country Code (515)
      if (imsi.startsWith("515")) {
        // MNC: 02 = Globe / TM
        if (imsi.substring(3).startsWith("02")) {
          Serial.println("[NETWORK] Auto-Detected: Globe / TM SIM.");
          return "http.globe.com.ph";
        }
        // MNC: 03 = Smart / TNT
        else if (imsi.substring(3).startsWith("03") || imsi.substring(3).startsWith("05")) {
          Serial.println("[NETWORK] Auto-Detected: Smart / TNT SIM.");
          return "internet";
        }
        // MNC: 18 = Dito
        else if (imsi.substring(3).startsWith("18") || imsi.substring(3).startsWith("66")) {
          Serial.println("[NETWORK] Auto-Detected: Dito SIM.");
          return "internet.dito.ph";
        }
      }
    }
  }
  Serial.println("[NETWORK] SIM detection failed or foreign SIM. Falling back to default APN: http.globe.com.ph");
  return "http.globe.com.ph";
}

// ============================================================================
// NEW INMP441 + Edge Impulse voice engine (HELP / TABANG)
// Keeps the same research alert path: GPS + SMS + Firestore via triggerEmergencyAlertProcess().
// ============================================================================

#define MIC_BLOCK_SAMPLES     (EI_CLASSIFIER_FREQUENCY / 50)
#define MIC_BLOCKS_PER_SLICE  (EI_CLASSIFIER_SLICE_SIZE / MIC_BLOCK_SAMPLES)

static float micDcX1 = 0.0f;
static float micDcY1 = 0.0f;
static bool micDcPrimed = false;
static volatile int micChannel = MIC_I2S_RIGHT_CHANNEL;

static TaskHandle_t micTaskHandle = nullptr;
static portMUX_TYPE micMux = portMUX_INITIALIZER_UNLOCKED;
static int16_t micSlice[2][EI_CLASSIFIER_SLICE_SIZE];
static uint16_t micSliceLevels[2][MIC_BLOCKS_PER_SLICE];
static volatile int8_t micReadySlot = -1;
static volatile int8_t micBusySlot = -1;
static volatile uint32_t micDroppedSlices = 0;
static float voiceRoomLevel = -1.0f;       // adaptive noise floor (mean abs level)
static uint8_t voiceNoiseCalCount = 0;     // quiet slices used to seed the floor
static uint8_t voiceHelpConfirmCount = 0;  // sticky hits inside VOICE_CONFIRM_WINDOW_MS
static unsigned long voiceHelpConfirmUntilMs = 0;
static float voiceHelpConfirmBest = 0.0f;
static float micAgcGain = MIC_AGC_START_GAIN;

// INMP441 24-bit word in 32-bit I2S slot -> DC block -> soft AGC -> int16 for Edge Impulse.
static inline int16_t micSampleFromRaw(int32_t raw32) {
  // Smaller shift = louder audio for the keyword model (must still clip to int16).
  int32_t s32 = raw32 >> MIC_I2S_SHIFT;
  if (s32 > 32767) s32 = 32767;
  if (s32 < -32768) s32 = -32768;

  float x = (float)s32;
  if (!micDcPrimed) {
    micDcPrimed = true;
    micDcX1 = x;
    micDcY1 = 0.0f;
  }
  float y = x - micDcX1 + 0.995f * micDcY1;
  micDcX1 = x;
  micDcY1 = y;

  y *= micAgcGain;
  if (y > 32767.0f) y = 32767.0f;
  if (y < -32768.0f) y = -32768.0f;
  return (int16_t)y;
}

static void micCaptureTask(void* arg) {
  static int32_t raw[256];
  uint8_t writeSlot = 0;
  size_t fill = 0;
  uint32_t levelSum = 0;
  double rmsAcc = 0.0;
  uint32_t rmsCount = 0;

  for (;;) {
    // Modem owns GPIO25/33 — I2S driver is uninstalled; do not call i2s_read.
    if (modemOwnsSharedPins || !i2sDriverInstalled) {
      vTaskDelay(pdMS_TO_TICKS(40));
      continue;
    }

    size_t bytesRead = 0;
    // Timed read so claimModemBus can stop I2S (portMAX_DELAY blocked GNSS/AT).
    esp_err_t err = i2s_read(I2S_PORT, raw, sizeof(raw), &bytesRead, pdMS_TO_TICKS(40));
    if (err != ESP_OK || bytesRead == 0) {
      vTaskDelay(pdMS_TO_TICKS(5));
      continue;
    }

    const bool storing = !micPaused;
    if (!storing) {
      fill = 0;
      levelSum = 0;
      rmsAcc = 0.0;
      rmsCount = 0;
    }

    // Stereo DMA: each frame = L then R. This board's mic is on RIGHT.
    size_t frames = (bytesRead / sizeof(int32_t)) / 2;
    for (size_t f = 0; f < frames; f++) {
      int32_t word = raw[f * 2 + micChannel];
      if (!storing) continue;

      int16_t sample = micSampleFromRaw(word);
      micSlice[writeSlot][fill++] = sample;
      levelSum += (uint32_t)abs((int32_t)sample);
      rmsAcc += (double)sample * (double)sample;
      rmsCount++;

      if ((fill % MIC_BLOCK_SAMPLES) == 0) {
        size_t block = (fill / MIC_BLOCK_SAMPLES) - 1;
        if (block < MIC_BLOCKS_PER_SLICE) {
          uint32_t level = levelSum / MIC_BLOCK_SAMPLES;
          micSliceLevels[writeSlot][block] = (level > 65535) ? 65535 : (uint16_t)level;
        }
        levelSum = 0;
      }

      if (fill >= EI_CLASSIFIER_SLICE_SIZE) {
        // Slow AGC update from this finished slice (before classifiers see the next one).
        if (rmsCount > 0) {
          float rms = sqrtf((float)(rmsAcc / (double)rmsCount));
          if (rms < 1.0f) rms = 1.0f;
          float want = MIC_AGC_TARGET_RMS / rms;
          if (want < MIC_AGC_MIN_GAIN) want = MIC_AGC_MIN_GAIN;
          if (want > MIC_AGC_MAX_GAIN) want = MIC_AGC_MAX_GAIN;
          micAgcGain = micAgcGain * 0.85f + want * 0.15f;
          if (micAgcGain < MIC_AGC_MIN_GAIN) micAgcGain = MIC_AGC_MIN_GAIN;
          if (micAgcGain > MIC_AGC_MAX_GAIN) micAgcGain = MIC_AGC_MAX_GAIN;
        }
        rmsAcc = 0.0;
        rmsCount = 0;

        portENTER_CRITICAL(&micMux);
        uint32_t dropped = micDroppedSlices;
        if (micReadySlot >= 0) dropped++;
        uint8_t otherSlot = writeSlot ^ 1;
        if (micBusySlot == (int8_t)otherSlot) {
          dropped++;
        } else {
          micReadySlot = (int8_t)writeSlot;
          writeSlot = otherSlot;
        }
        micDroppedSlices = dropped;
        portEXIT_CRITICAL(&micMux);
        fill = 0;
        levelSum = 0;
      }
    }
  }
}

bool initI2SMicrophone() {
#if !ENABLE_MIC_I2S
  Serial.println("[I2S] Skipped — ENABLE_MIC_I2S=0 (GPS test).");
  return false;
#endif
  Serial.println("[I2S] Initializing INMP441 (RIGHT channel + AGC) for Edge Impulse...");

  // If re-entering after an SOS, previous uninstall may have left pins as GPIO.
  if (i2sDriverInstalled) {
    i2s_driver_uninstall(I2S_PORT);
    i2sDriverInstalled = false;
  }
  modemOwnsSharedPins = false;

  i2s_config_t i2s_config = {
    .mode = (i2s_mode_t)(I2S_MODE_MASTER | I2S_MODE_RX),
    .sample_rate = SAMPLE_RATE,
    .bits_per_sample = I2S_BITS_PER_SAMPLE_32BIT,
    .channel_format = I2S_CHANNEL_FMT_RIGHT_LEFT,
#if defined(I2S_COMM_FORMAT_STAND_I2S)
    .communication_format = I2S_COMM_FORMAT_STAND_I2S,
#else
    .communication_format = (i2s_comm_format_t)(I2S_COMM_FORMAT_I2S),
#endif
    .intr_alloc_flags = ESP_INTR_FLAG_LEVEL1,
    .dma_buf_count = 8,
    .dma_buf_len = 128,
    .use_apll = false,
    .tx_desc_auto_clear = false,
    .fixed_mclk = 0
  };

  i2s_pin_config_t pin_config = {
    .bck_io_num = I2S_SCK,
    .ws_io_num = I2S_WS,
    .data_out_num = I2S_PIN_NO_CHANGE,
    .data_in_num = I2S_SD
  };

  esp_err_t err = i2s_driver_install(I2S_PORT, &i2s_config, 0, NULL);
  if (err != ESP_OK) {
    Serial.printf("[I2S] ERROR: Driver install failed (%d)\n", err);
    i2sDriverInstalled = false;
    return false;
  }
  i2sDriverInstalled = true;
  err = i2s_set_pin(I2S_PORT, &pin_config);
  if (err != ESP_OK) {
    Serial.printf("[I2S] ERROR: Set pin failed (%d)\n", err);
    i2s_driver_uninstall(I2S_PORT);
    i2sDriverInstalled = false;
    return false;
  }
  gpio_set_pull_mode((gpio_num_t)I2S_SD, GPIO_PULLDOWN_ONLY);

  Serial.println("[I2S] Warming up INMP441...");
  unsigned long warmStart = millis();
  while (millis() - warmStart < 500) {
    int32_t dummy[64];
    size_t n = 0;
    i2s_read(I2S_PORT, dummy, sizeof(dummy), &n, pdMS_TO_TICKS(20));
  }

  // Quick L/R energy check (confirm RIGHT still carries the mic).
  micDcPrimed = false;
  uint64_t energy[2] = { 0, 0 };
  uint32_t frames = 0;
  unsigned long calStart = millis();
  while (millis() - calStart < 400) {
    int32_t buf[128];
    size_t n = 0;
    i2s_read(I2S_PORT, buf, sizeof(buf), &n, pdMS_TO_TICKS(20));
    size_t fr = (n / sizeof(int32_t)) / 2;
    for (size_t f = 0; f < fr; f++) {
      int32_t l = buf[f * 2] >> MIC_I2S_SHIFT;
      int32_t r = buf[f * 2 + 1] >> MIC_I2S_SHIFT;
      energy[0] += (uint32_t)abs(l);
      energy[1] += (uint32_t)abs(r);
      frames++;
    }
  }
  if (frames > 0 && energy[0] > energy[1] * 2) {
    micChannel = 0;
  } else {
    micChannel = 1;
  }
  Serial.printf("[I2S] Energy L=%llu R=%llu -> using %s (shift=%d)\n",
                (unsigned long long)(frames ? energy[0] / frames : 0),
                (unsigned long long)(frames ? energy[1] / frames : 0),
                micChannel ? "RIGHT" : "LEFT", MIC_I2S_SHIFT);
  Serial.println("[I2S] Tip: when you say HELP, Serial lvl should jump to ~2000–12000.");
  Serial.println("[I2S] If lvl stays under ~800, lower MIC_I2S_SHIFT (try 11). If clipped, raise it.");

  micDcPrimed = false;
  micAgcGain = MIC_AGC_START_GAIN;
  micPaused = true;
  if (micTaskHandle == nullptr) {
    BaseType_t ok = xTaskCreatePinnedToCore(micCaptureTask, "mic_capture", 4096, nullptr, 5, &micTaskHandle, 0);
    if (ok != pdPASS) {
      micTaskHandle = nullptr;
      Serial.println("[I2S] ERROR: mic capture task failed.");
      return false;
    }
  }
  Serial.println("[I2S] INMP441 ready (DC + AGC). Say HELP close to the mic.");
  return true;
}

// Edge Impulse continuous classifier state.
// IMPORTANT: do NOT allocate EI_CLASSIFIER_RAW_SAMPLE_COUNT (32000) here — that is 64KB
// and can starve the ESP32 when TinyGSM/HTTP are also loaded. Use slice buffers only.
static int8_t ei_active_slot = -1;            // micSlice[] index the classifier is reading
static bool ei_classifier_inited = false;
static uint8_t ei_warmup_slices = 0;
static uint8_t voiceLoudBlocks[EI_CLASSIFIER_SLICES_PER_MODEL_WINDOW]; // speech-level blocks per recent slice
static uint8_t voiceLoudIndex = 0;
static uint8_t voiceHelpStreak = 0;           // Consecutive HELP-valid slices
static uint8_t voiceTabangStreak = 0;         // Consecutive TABANG-valid slices

// Strict case-insensitive full-string equality (NOT substring).
// Rejects "helpful", "helping", "tabangan", etc.
static bool labelEqualsExact(const char* label, const char* expected) {
  if (label == nullptr || expected == nullptr) return false;
  while (*label && *expected) {
    char a = *label++;
    char b = *expected++;
    if (a >= 'A' && a <= 'Z') a = (char)(a - 'A' + 'a');
    if (b >= 'A' && b <= 'Z') b = (char)(b - 'A' + 'a');
    if (a != b) return false;
  }
  return *label == 0 && *expected == 0;
}

// Extra scale applied in the EI callback so each slice lands near training RMS.
static float eiSliceScale = 1.0f;

// Callback used by run_classifier_continuous() — one slice of raw audio.
static int microphone_audio_signal_get_data(size_t offset, size_t length, float *out_ptr) {
  if (ei_active_slot < 0) return -1;
  numpy::int16_to_float(&micSlice[ei_active_slot][offset], out_ptr, length);
  if (eiSliceScale != 1.0f) {
    for (size_t i = 0; i < length; i++) {
      out_ptr[i] *= eiSliceScale;
    }
  }
  return 0;
}

static bool serialCmdEquals(const char* a, const char* b) {
  if (a == nullptr || b == nullptr) return false;
  while (*a && *b) {
    char ca = *a++;
    char cb = *b++;
    if (ca >= 'A' && ca <= 'Z') ca = (char)(ca - 'A' + 'a');
    if (cb >= 'A' && cb <= 'Z') cb = (char)(cb - 'A' + 'a');
    if (ca != cb) return false;
  }
  return *a == 0 && *b == 0;
}

// Record 2.0 s from INMP441 (same rate/window as the EI model) and stream int16 PCM
// over USB Serial for the PC script tools/record_inmp441_wav.py → Edge Impulse upload.
// Uses the existing capture-task slices (no second i2s_read — that deadlocks with the mic task).
static void recordMicClipToSerial(const char* label) {
  const size_t totalSamples = (size_t)EI_CLASSIFIER_RAW_SAMPLE_COUNT; // 32000 @ 16 kHz = 2.0 s
  const size_t slicesNeeded = (size_t)EI_CLASSIFIER_SLICES_PER_MODEL_WINDOW; // 4 x 0.5 s
  const char* lab = (label != nullptr && label[0]) ? label : "noise";

  Serial.println();
  Serial.printf("[REC] Preparing INMP441 capture (%u samples, %d Hz) label=%s\n",
                (unsigned)totalSamples, (int)SAMPLE_RATE, lab);
  Serial.println("[REC] Close Serial Monitor; use tools/record_inmp441_wav.py for clean WAV.");
  Serial.flush();

  if (micTaskHandle == nullptr) {
    Serial.println("[REC] ERROR: mic task not running.");
    return;
  }

  // Match live listening gain — high REC gain caused creeky clipped WAVs.
  float savedGain = micAgcGain;
  micAgcGain = MIC_AGC_START_GAIN;
  micPaused = false;
  ei_classifier_ready = false; // pause classify while we harvest slices

  portENTER_CRITICAL(&micMux);
  micReadySlot = -1;
  micBusySlot = -1;
  micDroppedSlices = 0;
  portEXIT_CRITICAL(&micMux);

  // Buffer the full 2.0 s first (contiguous), then send — Serial is too slow to stream live.
  int16_t* recBuf = (int16_t*)malloc(totalSamples * sizeof(int16_t));
  if (recBuf == nullptr) {
    Serial.println("[REC] ERROR: not enough RAM for 2s buffer.");
    micAgcGain = savedGain;
    recoverMicrophoneListening();
    return;
  }

  Serial.printf("[REC] Speak NOW: %s (2.0 seconds)\n", lab);
  Serial.flush();
  delay(400);

  size_t got = 0;
  for (size_t slice = 0; slice < slicesNeeded; slice++) {
    int8_t slot = -1;
    unsigned long waitStart = millis();
    while (slot < 0) {
      portENTER_CRITICAL(&micMux);
      slot = micReadySlot;
      if (slot >= 0) {
        micBusySlot = slot;
        micReadySlot = -1;
      }
      portEXIT_CRITICAL(&micMux);
      if (slot >= 0) break;
      if (millis() - waitStart > 3000) {
        Serial.println("[REC] ERROR: timeout waiting for mic slice.");
        free(recBuf);
        micAgcGain = savedGain;
        recoverMicrophoneListening();
        return;
      }
      delay(2);
    }

    const size_t n = (size_t)EI_CLASSIFIER_SLICE_SIZE;
    memcpy(recBuf + got, micSlice[slot], n * sizeof(int16_t));
    got += n;

    portENTER_CRITICAL(&micMux);
    micBusySlot = -1;
    portEXIT_CRITICAL(&micMux);
  }

  micAgcGain = savedGain;

  // Human text ends at START; after that only raw int16 PCM until END.
  Serial.printf("[REC] START label=%s rate=%d samples=%u\n",
                lab, (int)SAMPLE_RATE, (unsigned)got);
  Serial.flush();
  Serial.write((const uint8_t*)recBuf, got * sizeof(int16_t));
  Serial.flush();
  free(recBuf);

  Serial.println();
  Serial.printf("[REC] END label=%s samples=%u bytes=%u\n",
                lab, (unsigned)got, (unsigned)(got * sizeof(int16_t)));
  Serial.flush();

  recoverMicrophoneListening();
  Serial.println("[REC] Done. Classifier listening again.");
}

static bool serialCmdStartsWith(const char* line, const char* prefix) {
  if (line == nullptr || prefix == nullptr) return false;
  while (*prefix) {
    char a = *line++;
    char b = *prefix++;
    if (a >= 'A' && a <= 'Z') a = (char)(a - 'A' + 'a');
    if (b >= 'A' && b <= 'Z') b = (char)(b - 'A' + 'a');
    if (a != b) return false;
  }
  return true;
}

// USB Serial: REC help|tabang|noise = dataset capture ONLY.
// Typing HELP/TABANG must NOT bypass mic classification / trigger SOS.
static void serviceSerialVoiceCommands() {
  static char buf[40];
  static uint8_t len = 0;
  while (Serial.available() > 0) {
    char c = (char)Serial.read();
    if (c == '\r') continue;
    if (c == '\n') {
      buf[len] = 0;
      len = 0;

      if (serialCmdStartsWith(buf, "REC")) {
        const char* p = buf + 3;
        while (*p == ' ' || *p == '\t') p++;
        char label[16];
        size_t li = 0;
        while (*p && li + 1 < sizeof(label)) {
          char ch = *p++;
          if (ch >= 'A' && ch <= 'Z') ch = (char)(ch - 'A' + 'a');
          if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-') {
            label[li++] = ch;
          } else if (ch == ' ' || ch == '\t') {
            break;
          }
        }
        label[li] = 0;
        if (label[0] == 0) {
          strncpy(label, "noise", sizeof(label) - 1);
        }
        if (serialCmdEquals(label, "help")) {
          recordMicClipToSerial("help");
        } else if (serialCmdEquals(label, "tabang")) {
          recordMicClipToSerial("Tabang");
        } else if (serialCmdEquals(label, "noise") || serialCmdEquals(label, "unknown") ||
                   serialCmdEquals(label, "silence")) {
          recordMicClipToSerial("Noise");
        } else {
          recordMicClipToSerial(label);
        }
        continue;
      }

      // One controlled SMS via existing pipeline (configured guardian only).
      if (serialCmdEquals(buf, "TESTSMS") || serialCmdStartsWith(buf, "TESTSMS ")) {
        int idx = 1;
        const char* p = buf + 7;
        while (*p == ' ' || *p == '\t') p++;
        if (*p >= '0' && *p <= '9') {
          idx = atoi(p);
          if (idx < 1) idx = 1;
        }
        runManualSmsTest(idx);
        continue;
      }

      if (serialCmdEquals(buf, "CFGSYNC")) {
        Serial.println("[CONFIG] Manual CFGSYNC — pulling SOS recipients from Firestore...");
        claimModemBusFromI2S("CFGSYNC");
        const bool ok = fetchDeviceConfig(true);
        Serial.printf(
            "[CONFIG] CFGSYNC %s | parentPhone=%s | guardiansCsv=%s | cfgVer=%ld\n",
            ok ? "OK" : "FAIL",
            dynamicParentPhone.length() ? maskPhoneForLog(dynamicParentPhone).c_str() : "(empty)",
            dynamicGuardianPhonesCsv.length() ? maskPhoneForLog(dynamicGuardianPhonesCsv).c_str() : "(empty)",
            (long)dynamicConfigVersion);
        releaseModemBusToI2S();
        recoverMicrophoneListening();
        continue;
      }

      if (serialCmdEquals(buf, "MICDIAG") || serialCmdEquals(buf, "MICDIAG ON")) {
        micDiagEnabled = true;
        Serial.println("[MIC] Diagnostic mode ON (MICDIAG OFF to disable).");
        continue;
      }
      if (serialCmdEquals(buf, "MICDIAG OFF")) {
        micDiagEnabled = false;
        Serial.println("[MIC] Diagnostic mode OFF.");
        continue;
      }

      // Explicitly reject Serial SOS shortcuts — mic path only.
      if (serialCmdEquals(buf, "HELP") || serialCmdEquals(buf, "TABANG")) {
        Serial.println("[VOICE] Serial HELP/TABANG ignored (mic-only SOS). Use REC or TESTSMS.");
      }
      continue;
    }
    if (len + 1 < sizeof(buf)) {
      buf[len++] = c;
    } else {
      len = 0;
    }
  }
}

// Stop mic classify AND release shared DTR/RI pins so the A7670 can answer AT.
static void pauseMicrophoneForAlert() {
  claimModemBusFromI2S("SOS alert");
}

// Restart listening from a clean state: after boot, after an SOS, or after a failed classify.
void recoverMicrophoneListening() {
#if !ENABLE_MIC_I2S
  micPaused = true;
  ei_classifier_ready = false;
  i2sDriverInstalled = false;
  pinMode(BOARD_PIN_DTR, OUTPUT);
  digitalWrite(BOARD_PIN_DTR, LOW);
  return;
#endif
  micPaused = true;
  portENTER_CRITICAL(&micMux);
  micReadySlot = -1;
  micBusySlot = -1;
  micDroppedSlices = 0;
  portEXIT_CRITICAL(&micMux);

  ei_active_slot = -1;
  ei_warmup_slices = 0;
  voiceHelpStreak = 0;
  voiceTabangStreak = 0;
  voiceHelpConfirmCount = 0;
  voiceHelpConfirmUntilMs = 0;
  voiceHelpConfirmBest = 0.0f;
  voiceNoiseCalCount = 0;
  voiceFreshQuietStreak = 0;
  memset(voiceLoudBlocks, 0, sizeof(voiceLoudBlocks));
  voiceLoudIndex = 0;
  voiceSliceWasQuiet = true;
  voiceRoomLevel = -1.0f;
  micDcPrimed = false;
  micAgcGain = MIC_AGC_START_GAIN;
  // After SOS / rearm, classifier restart must not lock on leftover window energy.
  voiceFreshUtteranceRequired = true;
  voiceSawQuietSinceArm = false;

  releaseModemBusToI2S();
  if (!i2sDriverInstalled) {
    initI2SMicrophone();
  }

  if (ei_classifier_inited) {
    run_classifier_deinit();
  }
  run_classifier_init();
  ei_classifier_inited = true;
  ei_classifier_ready = true;
  micPaused = false;
}

// Official Edge Impulse continuous path:
// capture task fills a half-second slice -> run_classifier_continuous() ->
// strict exact HELP/TABANG only (no substring, no Serial SOS bypass).
bool checkVoiceHelpTrigger() {
  serviceSosButtons();
  if (sosPressPending) return false;
#if !ENABLE_MIC_I2S
  return false;
#endif
  serviceSerialVoiceCommands(); // REC training only — never returns SOS
  if (micTaskHandle == nullptr) return false;

  if (!ei_classifier_ready) {
    recoverMicrophoneListening();
  }

  // Collect the newest finished slice from the capture task.
  int8_t slot = -1;
  uint32_t droppedSlices = 0;
  portENTER_CRITICAL(&micMux);
  slot = micReadySlot;
  if (slot >= 0) {
    micBusySlot = slot;
    micReadySlot = -1;
  }
  droppedSlices = micDroppedSlices;
  micDroppedSlices = 0;
  portEXIT_CRITICAL(&micMux);

  if (slot < 0) {
    delay(2);
    return false;
  }
  voiceDiagT2 = millis(); // audio window / slice available

  // Light per-slice normalize only — never boost quiet ambient by 8x (false SOS cause).
  {
    double acc = 0.0;
    for (size_t i = 0; i < EI_CLASSIFIER_SLICE_SIZE; i++) {
      float s = (float)micSlice[slot][i];
      acc += (double)s * (double)s;
    }
    float rms = sqrtf((float)(acc / (double)EI_CLASSIFIER_SLICE_SIZE));
    if (rms < 1.0f) rms = 1.0f;
    float scale = MIC_AGC_TARGET_RMS / rms;
    if (scale < 0.5f) scale = 0.5f;
    if (scale > MIC_SLICE_SCALE_MAX) scale = MIC_SLICE_SCALE_MAX;
    eiSliceScale = scale;
  }

  // Loudness of this slice, in 20 ms blocks.
  uint16_t sliceQuietest = 65535;
  uint16_t sliceLoudest = 0;
  uint32_t sliceLevelSum = 0;
  for (size_t b = 0; b < MIC_BLOCKS_PER_SLICE; b++) {
    uint16_t level = micSliceLevels[slot][b];
    sliceLevelSum += level;
    if (level < sliceQuietest) sliceQuietest = level;
    if (level > sliceLoudest) sliceLoudest = level;
  }
  const float sliceMean =
      (float)sliceLevelSum / (float)MIC_BLOCKS_PER_SLICE;
  const float peakOverMean =
      (sliceMean > 1.0f) ? ((float)sliceLoudest / sliceMean) : 1.0f;

  // Adaptive noise floor seeded from quietest part of first slice (not speech peaks).
  // Preliminary speechLevel uses last floor (refined after classify for logging).
  if (voiceRoomLevel < 0.0f) {
    voiceRoomLevel = (float)sliceQuietest;
    if (voiceRoomLevel < 1.0f) voiceRoomLevel = (float)sliceMean;
  }
  if (voiceRoomLevel < VOICE_NOISE_FLOOR_MIN) voiceRoomLevel = VOICE_NOISE_FLOOR_MIN;
  if (voiceRoomLevel > VOICE_NOISE_FLOOR_MAX) voiceRoomLevel = VOICE_NOISE_FLOOR_MAX;

  float speechLevel = voiceRoomLevel * VOICE_SPEECH_OVER_FLOOR;
  if (speechLevel < VOICE_SPEECH_THRESHOLD_MIN) speechLevel = VOICE_SPEECH_THRESHOLD_MIN;
  if (speechLevel > VOICE_SPEECH_THRESHOLD_MAX) speechLevel = VOICE_SPEECH_THRESHOLD_MAX;

  uint8_t loudBlocks = 0;
  for (size_t b = 0; b < MIC_BLOCKS_PER_SLICE; b++) {
    if ((float)micSliceLevels[slot][b] >= speechLevel) loudBlocks++;
  }
  voiceLoudBlocks[voiceLoudIndex] = loudBlocks;
  voiceLoudIndex = (uint8_t)((voiceLoudIndex + 1) % EI_CLASSIFIER_SLICES_PER_MODEL_WINDOW);

  uint16_t windowLoudBlocks = 0;
  for (size_t i = 0; i < EI_CLASSIFIER_SLICES_PER_MODEL_WINDOW; i++) {
    windowLoudBlocks += voiceLoudBlocks[i];
  }

  // Classify every slice, quiet or not, so the model's rolling 2 s window stays continuous.
  signal_t signal;
  signal.total_length = EI_CLASSIFIER_SLICE_SIZE;
  signal.get_data = &microphone_audio_signal_get_data;

  ei_active_slot = slot;
  ei_impulse_result_t result = { 0 };
  voiceDiagT3 = millis(); // inference starts
  EI_IMPULSE_ERROR r = run_classifier_continuous(&signal, &result, false);
  voiceDiagT4 = millis(); // inference completes
  ei_active_slot = -1;

  portENTER_CRITICAL(&micMux);
  micBusySlot = -1; // capture task may reuse this slice
  portEXIT_CRITICAL(&micMux);

  if (r != EI_IMPULSE_OK) {
    Serial.printf("[VOICE] run_classifier_continuous failed (%d). Recovering.\n", r);
    recoverMicrophoneListening();
    return false;
  }

  // The first full window needs 4 slices (2 s).
  if (ei_warmup_slices < EI_CLASSIFIER_SLICES_PER_MODEL_WINDOW) {
    ei_warmup_slices++;
    voiceSliceWasQuiet = true;
    if (ei_warmup_slices == EI_CLASSIFIER_SLICES_PER_MODEL_WINDOW) {
      Serial.println("[VOICE] Microphone audio captured");
      Serial.printf("[VOICE] Audio format validated (%d Hz, int16, continuous %d-slice window)\n",
                    (int)EI_CLASSIFIER_FREQUENCY, (int)EI_CLASSIFIER_SLICES_PER_MODEL_WINDOW);
      Serial.printf("[VOICE] Listening on the %s slot. Room noise level %.0f. Speech counts from level %.0f.\n",
                    micChannel ? "RIGHT" : "LEFT", voiceRoomLevel, speechLevel);
      // Must stay well under 500 ms, or half-second slices are skipped.
      Serial.printf("[VOICE] Classifier takes %d ms per half-second slice.\n",
                    (int)(result.timing.dsp + result.timing.classification));
    }
    return false;
  }

  if (millis() - systemBootReadyTime < BOOT_GRACE_PERIOD_MS) {
    voiceSliceWasQuiet = true;
    return false;
  }

  // Only wipe sticky confirm when several slices were lost (one drop is common under load).
  if (droppedSlices > 2) {
    voiceHelpStreak = 0;
    voiceTabangStreak = 0;
    voiceHelpConfirmCount = 0;
    voiceHelpConfirmUntilMs = 0;
    voiceHelpConfirmBest = 0.0f;
  }

  float helpScore = 0.0f;
  float tabangScore = 0.0f;
  float noiseScore = 0.0f;
  const char* topLabel = nullptr;
  float topScore = -1.0f;
  bool sawUnknownLabel = false;

  for (size_t ix = 0; ix < EI_CLASSIFIER_LABEL_COUNT; ix++) {
    const char* label = result.classification[ix].label;
    float score = result.classification[ix].value;
    if (label == nullptr) continue;

    if (score > topScore) {
      topScore = score;
      topLabel = label;
    }

    // Exact labels only — model classes are "help", "Tabang", "Noise".
    if (labelEqualsExact(label, "help")) {
      helpScore = score;
    } else if (labelEqualsExact(label, "Tabang")) {
      tabangScore = score;
    } else if (labelEqualsExact(label, "Noise") ||
               labelEqualsExact(label, "unknown") ||
               labelEqualsExact(label, "silence")) {
      noiseScore = score;
    } else {
      sawUnknownLabel = true;
    }
  }

  // Soft energy gate — spoken HELP levels are often only slightly above floor.
  const float snrOverRoom =
      (voiceRoomLevel > 1.0f) ? ((float)sliceLoudest / voiceRoomLevel) : 1.0f;

  float softNeed = voiceRoomLevel * VOICE_SOFT_OVER_FLOOR;
  if (softNeed < VOICE_SPEECH_THRESHOLD_MIN * 0.70f) softNeed = VOICE_SPEECH_THRESHOLD_MIN * 0.70f;
  // Used only for keyword accept — keep permissive so real HELP is not rejected.
  const bool softSpeech =
      ((float)sliceLoudest >= softNeed) ||
      ((float)sliceMean >= voiceRoomLevel * 1.03f) ||
      (snrOverRoom >= 1.08f);

  const bool midEnergy =
      ((float)sliceLoudest >= speechLevel) ||
      ((float)sliceLoudest >= softNeed) ||
      (snrOverRoom >= VOICE_MID_SNR_MIN && (float)sliceMean >= voiceRoomLevel * 1.04f);
  const bool midShape =
      (peakOverMean >= VOICE_MID_PEAK_OVER_MEAN) ||
      (snrOverRoom >= VOICE_MID_SNR_MIN) ||
      (loudBlocks >= 1) ||
      (windowLoudBlocks >= 1);
  const bool speechHeard = midEnergy && midShape;

  const bool helpIsTop = labelEqualsExact(topLabel, "help");
  const bool helpStrong = (helpScore >= HELP_SCORE_INSTANT) && helpIsTop;
  const bool helpNearStrong = (helpScore >= HELP_SCORE_NEAR_STRONG) && helpIsTop;

  // HELP-only: top label + beat Noise/Tabang. Near-strong skips absolute Noise cap.
  const bool helpClassOk =
      helpIsTop &&
      (helpScore >= HELP_SCORE_MIN) &&
      (helpScore >= tabangScore + VOICE_LABEL_MARGIN) &&
      (helpScore >= noiseScore + VOICE_KEYWORD_MARGIN) &&
      (helpStrong || helpNearStrong || noiseScore <= VOICE_NOISE_MAX);
  (void)VOICE_ACCEPT_TABANG;

  const bool helpHit = helpClassOk && (helpStrong || softSpeech || speechHeard);
  // Instant SOS on clear HELP (≥0.75 top) — do not wait an extra sticky slice.
  // Mid-confidence (≥0.65) still uses sticky 2-hit confirmation.
  const bool helpInstant = helpHit && (helpStrong || helpNearStrong);

  if (helpHit || helpClassOk || helpScore >= 0.55f || softSpeech || speechHeard) {
    if (voiceDiagT1 == 0) voiceDiagT1 = millis();
  }
  if (helpClassOk || helpHit) {
    if (voiceDiagT5 == 0) voiceDiagT5 = millis();
  }

  // Quiet / floor tracking — energy + model Noise. Keep strict for floor updates.
  const bool ambientQuiet =
      (noiseScore >= 0.50f) &&
      (helpScore < 0.35f) &&
      (tabangScore < 0.35f) &&
      ((float)sliceLoudest < speechLevel) &&
      ((float)sliceMean <= voiceRoomLevel * 1.15f);

  // After SOS/rearm: require brief quiet, then quiet→speech edge, before HELP counts.
  // Softened vs prior (help<0.35 && noise>=0.45) which stayed stuck in need_fresh.
  const bool freshQuietSlice =
      ambientQuiet ||
      ((helpScore < 0.42f) && (tabangScore < 0.42f) &&
       ((noiseScore >= 0.40f) || ((float)sliceLoudest <= speechLevel * 0.95f)));
  if (voiceFreshUtteranceRequired) {
    if (freshQuietSlice) {
      if (voiceFreshQuietStreak < 60000) voiceFreshQuietStreak++;
      if (voiceFreshQuietStreak >= VOICE_FRESH_QUIET_SLICES) {
        voiceFreshUtteranceRequired = false;
        voiceSawQuietSinceArm = true;
        voiceHelpConfirmCount = 0;
        voiceHelpConfirmUntilMs = 0;
        voiceHelpConfirmBest = 0.0f;
        voiceFreshQuietStreak = 0;
        Serial.println("[VOICE] Fresh utterance armed (quiet seen).");
      }
    } else {
      // Do not fully zero streak on mild residual HELP energy — only on strong hits.
      if (helpHit || helpScore >= 0.55f) {
        voiceFreshQuietStreak = 0;
        static unsigned long lastFreshRejectLog = 0;
        if (helpHit && millis() - lastFreshRejectLog > 3000) {
          lastFreshRejectLog = millis();
          Serial.println("[VOICE] Ignoring HELP — need silence first (fresh utterance).");
        }
      }
    }
  } else if (freshQuietSlice) {
    voiceSawQuietSinceArm = true;
  }

  const bool noiseDominant = ambientQuiet;
  // Never raise/seed noise floor while HELP energy is present (was treating speech as room noise).
  const bool allowFloorSample =
      (helpScore < 0.40f) && (tabangScore < 0.40f) &&
      ((float)sliceMean <= (float)sliceQuietest * 1.20f);
  if ((noiseDominant || voiceNoiseCalCount < VOICE_NOISE_CAL_SLICES) && allowFloorSample) {
    float sample = (float)sliceMean;
    if (voiceNoiseCalCount < VOICE_NOISE_CAL_SLICES) {
      voiceRoomLevel = (voiceNoiseCalCount == 0)
                           ? sample
                           : (voiceRoomLevel * 0.7f + sample * 0.3f);
      voiceNoiseCalCount++;
      if (voiceRoomLevel > VOICE_NOISE_FLOOR_MAX) voiceRoomLevel = VOICE_NOISE_FLOOR_MAX;
      if (voiceRoomLevel < VOICE_NOISE_FLOOR_MIN) voiceRoomLevel = VOICE_NOISE_FLOOR_MIN;
      if (voiceNoiseCalCount == VOICE_NOISE_CAL_SLICES) {
        float shownSpeech = voiceRoomLevel * VOICE_SPEECH_OVER_FLOOR;
        if (shownSpeech > VOICE_SPEECH_THRESHOLD_MAX) shownSpeech = VOICE_SPEECH_THRESHOLD_MAX;
        Serial.printf("[MIC] Noise-floor calibrated: %.0f (speech threshold %.0f)\n",
                      voiceRoomLevel, shownSpeech);
      }
    } else if (sample < voiceRoomLevel) {
      voiceRoomLevel += (sample - voiceRoomLevel) * 0.35f;
    } else {
      voiceRoomLevel += (sample - voiceRoomLevel) * 0.015f; // slower rise
    }
    if (voiceRoomLevel < VOICE_NOISE_FLOOR_MIN) voiceRoomLevel = VOICE_NOISE_FLOOR_MIN;
    if (voiceRoomLevel > VOICE_NOISE_FLOOR_MAX) voiceRoomLevel = VOICE_NOISE_FLOOR_MAX;
    speechLevel = voiceRoomLevel * VOICE_SPEECH_OVER_FLOOR;
    if (speechLevel < VOICE_SPEECH_THRESHOLD_MIN) speechLevel = VOICE_SPEECH_THRESHOLD_MIN;
    if (speechLevel > VOICE_SPEECH_THRESHOLD_MAX) speechLevel = VOICE_SPEECH_THRESHOLD_MAX;
  }

  // Sticky confirm: first HELP hit opens a window; second hit (or instant) confirms.
  // Soft follow-up hit allowed after a strong first so a dip to ~0.55–0.60 still completes.
  const bool allowConfirmProgress =
      !voiceFreshUtteranceRequired && voiceSawQuietSinceArm && !emergencyAlertBusy;
  const bool confirmWindowOpen =
      (voiceHelpConfirmCount > 0) && (millis() <= voiceHelpConfirmUntilMs);
  const bool helpFollowHit =
      confirmWindowOpen &&
      helpIsTop &&
      (helpScore >= HELP_SCORE_CONFIRM_FOLLOW) &&
      (helpScore >= noiseScore + VOICE_KEYWORD_MARGIN) &&
      (softSpeech || speechHeard || helpScore >= HELP_SCORE_MIN);
  const bool helpHitForConfirm = helpHit || helpFollowHit;

  if (allowConfirmProgress && helpHitForConfirm) {
    if (voiceHelpConfirmCount == 0 || millis() > voiceHelpConfirmUntilMs) {
      voiceHelpConfirmCount = 1;
      voiceHelpConfirmUntilMs = millis() + VOICE_CONFIRM_WINDOW_MS;
      voiceHelpConfirmBest = helpScore;
    } else {
      voiceHelpConfirmCount++;
      if (helpScore > voiceHelpConfirmBest) voiceHelpConfirmBest = helpScore;
    }
  } else if (voiceHelpConfirmCount > 0 && millis() > voiceHelpConfirmUntilMs) {
    // Window ended without confirmation — clear. Do not clear on mid-window weak Noise.
    voiceHelpConfirmCount = 0;
    voiceHelpConfirmBest = 0.0f;
  }
  voiceHelpStreak = voiceHelpConfirmCount;
  voiceTabangStreak = 0;

  // Rearm quiet = low HELP/TABANG energy (aligned with softened fresh-quiet).
  const bool rearmQuietSlice =
      (helpScore < 0.40f) && (tabangScore < 0.40f) &&
      ((noiseScore >= 0.40f) || ((float)sliceLoudest <= speechLevel * 0.95f));
  voiceSliceWasQuiet = noiseDominant;
  if (rearmQuietSlice) {
    if (voiceQuietStreak < 60000) voiceQuietStreak++;
  } else {
    voiceQuietStreak = 0;
  }

  static unsigned long lastHeardLog = 0;
  static unsigned long lastRejectLog = 0;
  static unsigned long lastWaitLog = 0;
  static unsigned long lastDiagLog = 0;

  const bool voiceActivity =
      helpHit || helpClassOk || helpScore >= 0.55f;
  const bool interesting = voiceActivity || micDiagEnabled;

  if (interesting && (millis() - lastDiagLog > VOICE_DIAG_LOG_MS)) {
    lastDiagLog = millis();
    Serial.printf("[VOICE] HELP: %.2f | NOISE: %.2f | confirm %u/%u | speech=%s help=%s%s\n",
                  helpScore, noiseScore,
                  (unsigned)voiceHelpConfirmCount, (unsigned)VOICE_HITS_REQUIRED,
                  (speechHeard || softSpeech) ? "PASS" : "FAIL",
                  helpHit ? "PASS" : "FAIL",
                  voiceFreshUtteranceRequired ? " | need_fresh" : "");
  }

  if (voiceActivity && (millis() - lastHeardLog > VOICE_HEARD_LOG_MS) && !micDiagEnabled) {
    lastHeardLog = millis();
    Serial.printf("[VOICE] Heard voice (lvl %u mean %.0f): help=%.2f Noise=%.2f\n",
                  sliceLoudest, sliceMean, helpScore, noiseScore);
  }

  if (millis() - lastRejectLog > 3000) {
    if (sawUnknownLabel && topLabel != nullptr &&
        !labelEqualsExact(topLabel, "help") &&
        !labelEqualsExact(topLabel, "Tabang") &&
        !labelEqualsExact(topLabel, "Noise")) {
      lastRejectLog = millis();
      Serial.printf("[VOICE] Rejected: invalid label '%s'\n", topLabel);
    } else if (helpClassOk && !(helpStrong || softSpeech || speechHeard)) {
      lastRejectLog = millis();
      Serial.printf("[VOICE] Rejected: HELP no speech energy (lvl %u need %.0f)\n",
                    sliceLoudest, speechLevel);
    } else if (helpScore >= 0.45f && !helpClassOk) {
      lastRejectLog = millis();
      if (!helpIsTop) {
        Serial.printf("[VOICE] Rejected: top=%s (help=%.2f Noise=%.2f)\n",
                      topLabel != nullptr ? topLabel : "?", helpScore, noiseScore);
      } else if (helpScore < noiseScore + VOICE_KEYWORD_MARGIN) {
        Serial.printf("[VOICE] Rejected: HELP vs Noise (%.2f vs %.2f)\n",
                      helpScore, noiseScore);
      } else if (helpScore < tabangScore + VOICE_LABEL_MARGIN) {
        Serial.printf("[VOICE] Rejected: HELP vs Tabang (%.2f vs %.2f)\n",
                      helpScore, tabangScore);
      } else {
        Serial.printf("[VOICE] Rejected: HELP confidence (help=%.2f Noise=%.2f)\n",
                      helpScore, noiseScore);
      }
    }
  }

  if (allowConfirmProgress && helpHit && !helpInstant &&
      voiceHelpConfirmCount < VOICE_HITS_REQUIRED &&
      (millis() - lastWaitLog > 1200)) {
    lastWaitLog = millis();
    unsigned long left = 0;
    if (millis() < voiceHelpConfirmUntilMs) left = voiceHelpConfirmUntilMs - millis();
    Serial.printf("[VOICE] HELP confirm %u/%u (window %lu ms left, best=%.2f)\n",
                  (unsigned)voiceHelpConfirmCount, (unsigned)VOICE_HITS_REQUIRED,
                  left, voiceHelpConfirmBest);
  }

  const bool helpConfirmed =
      allowConfirmProgress &&
      (helpInstant || (voiceHelpConfirmCount >= VOICE_HITS_REQUIRED));

  if (!helpConfirmed) {
    return false;
  }

  // Absolute cooldown: even if armed glitches, never re-fire SMS during lockout.
  const bool inCooldownCooldown =
      (lastVoiceTriggerTime > 0) &&
      ((millis() - lastVoiceTriggerTime) < VOICE_COOLDOWN_MS);

  // One-shot latch: if already locked / busy / in grace / cooldown, never start another SMS.
  if (!voiceDetectorArmed || emergencyAlertBusy || inCooldownCooldown ||
      millis() < voiceRearmGraceUntilMs) {
    voiceHelpConfirmCount = 0;
    voiceHelpConfirmUntilMs = 0;
    voiceHelpConfirmBest = 0.0f;
    voiceHelpStreak = 0;
    static unsigned long lastDupNote = 0;
    if (millis() - lastDupNote > 3000) {
      lastDupNote = millis();
      if (emergencyAlertBusy || !voiceDetectorArmed || inCooldownCooldown) {
        Serial.println("[VOICE] Duplicate HELP ignored — voice SOS locked.");
      } else {
        Serial.println("[VOICE] HELP heard during grace — ignored (say fresh HELP after grace).");
      }
    }
    return false;
  }

  // Disarm IMMEDIATELY so the continuous classifier cannot re-enter this path.
  voiceDetectorArmed = false;
  lastVoiceTriggerTime = millis();
  voiceSawQuietSinceArm = false;
  lastVoiceKeyword = "HELP";
  const float confirmBest = voiceHelpConfirmBest > 0.0f ? voiceHelpConfirmBest : helpScore;
  voiceHelpConfirmCount = 0;
  voiceHelpConfirmUntilMs = 0;
  voiceHelpConfirmBest = 0.0f;
  voiceHelpStreak = 0;
  voiceTabangStreak = 0;
  voiceQuietStreak = 0;
  voiceFreshQuietStreak = 0;
  voiceFreshUtteranceRequired = true;
  voiceDiagT6 = millis(); // HELP confirmation completed
  Serial.println("[VOICE] Exact Keyword: HELP");
  Serial.printf("[VOICE] Confirmed HELP (help=%.2f best=%.2f Noise=%.2f %s)\n",
                helpScore, confirmBest, noiseScore,
                helpInstant ? "instant" : "sticky-2");
  // Latency report: activity → classification → confirm (does not include SMS).
  if (voiceDiagT1 > 0 && voiceDiagT6 >= voiceDiagT1) {
    Serial.printf(
        "[VOICE][LATENCY] T1->T5 class=%lums | T5->T6 confirm=%lums | T1->T6 total=%lums | "
        "infer=%lums | mode=%s\n",
        (voiceDiagT5 > voiceDiagT1) ? (voiceDiagT5 - voiceDiagT1) : 0UL,
        (voiceDiagT6 > voiceDiagT5 && voiceDiagT5 > 0) ? (voiceDiagT6 - voiceDiagT5) : 0UL,
        voiceDiagT6 - voiceDiagT1,
        (voiceDiagT4 > voiceDiagT3) ? (voiceDiagT4 - voiceDiagT3) : 0UL,
        helpInstant ? "instant" : "sticky-2");
  }
  return true;
}


// PATCH emergency_alerts/{docId} → false_alarm (same card on Parent Alerts).
bool patchFalseAlarmToFirestore(const String& docId) {
  if (docId.length() == 0) return false;

  Serial.printf("[FIREBASE] PATCH false_alarm on emergency_alerts/%s\n",
                docId.c_str());
  String response;
  flushModemBuffer();
  ensureModemResponsive("before false-alarm PATCH");
  if (!ensureAppNetwork()) {
    Serial.println("[FIREBASE] Packet data unavailable for false-alarm PATCH.");
  }

  String rfcTimestamp = getNetworkTimeRFC3339();
  String jsonBody = "{\"fields\":{";
  jsonBody += "\"status\":{\"stringValue\":\"false_alarm\"},";
  jsonBody += "\"falseAlarm\":{\"booleanValue\":true},";
  jsonBody +=
      "\"cancellationSource\":{\"stringValue\":\"PHYSICAL_BUTTON_LONG_PRESS\"},";
  jsonBody +=
      "\"cancellationReason\":{\"stringValue\":\"SOS button held ≥3s — ACTIVE alert cancelled as FALSE_ALARM\"},";
  jsonBody += "\"falseAlarmAt\":{\"timestampValue\":\"" + rfcTimestamp + "\"},";
  jsonBody += "\"falseAlarmBy\":{\"stringValue\":\"" + String(DEVICE_ID) + "\"},";
  jsonBody +=
      "\"message\":{\"stringValue\":\"SAFEWALK FALSE ALARM: Previous SOS cancelled by 3s button hold — no further emergency.\"},";
  jsonBody +=
      "\"smsSubmissionStatus\":{\"stringValue\":\"cancelled_false_alarm_hold\"}";
  jsonBody += "}}";

  String url = "https://firestore.googleapis.com/v1/projects/";
  url += FIREBASE_PROJECT_ID;
  url += "/databases/%28default%29/documents/emergency_alerts/";
  url += docId;
  url += "?updateMask.fieldPaths=status";
  url += "&updateMask.fieldPaths=falseAlarm";
  url += "&updateMask.fieldPaths=cancellationSource";
  url += "&updateMask.fieldPaths=cancellationReason";
  url += "&updateMask.fieldPaths=falseAlarmAt";
  url += "&updateMask.fieldPaths=falseAlarmBy";
  url += "&updateMask.fieldPaths=message";
  url += "&updateMask.fieldPaths=smsSubmissionStatus";
  url += "&key=";
  url += FIREBASE_API_KEY;

  const int kMaxAttempts = 3;
  for (int attempt = 1; attempt <= kMaxAttempts; attempt++) {
    Serial.printf("[FIREBASE] False-alarm PATCH attempt %d/%d\n", attempt,
                  kMaxAttempts);
    flushModemBuffer();
    sendATCommand("AT+HTTPTERM", response, 2000);
    delay(attempt == 1 ? 300 : 600);

    const int sslVersion = (attempt == 1) ? 4 : 3;
    sendATCommand("AT+CSSLCFG=\"authmode\",0,0", response, 2000);
    sendATCommand("AT+CSSLCFG=\"sslversion\",0," + String(sslVersion), response,
                  2000);
    sendATCommand("AT+CSSLCFG=\"ignorelocaltime\",0,1", response, 2000);
    sendATCommand("AT+CSSLCFG=\"enableSNI\",0,1", response, 2000);

    if (!sendATCommand("AT+HTTPINIT", response, 4000)) {
      if (attempt < kMaxAttempts) {
        recoverAppNetworkForHttps(-1);
        continue;
      }
      return false;
    }
    sendATCommand("AT+HTTPSSL=1", response, 2000);
    if (!sendATCommand("AT+HTTPPARA=\"CID\",1", response, 2000)) {
      sendATCommand("AT+HTTPPARA=\"CID\",0", response, 2000);
    }
    sendATCommand("AT+HTTPPARA=\"SSLCFG\",0", response, 2000);
    sendATCommand("AT+HTTPPARA=\"URL\",\"" + url + "\"", response, 2000);
    sendATCommand("AT+HTTPPARA=\"CONTENT\",\"application/json\"", response, 2000);

    modemSerial.println("AT+HTTPDATA=" + String(jsonBody.length()) + ",10000");
    delay(200);
    modemSerial.print(jsonBody);
    delay(500);

    modemSerial.println("AT+HTTPACTION=5");  // PATCH
    int httpCode = -1;
    int dataLen = 0;
    bool got = waitHttpActionResult(5, httpCode, dataLen, 45000UL);
    sendATCommand("AT+HTTPTERM", response, 2000);

    if (got && (httpCode == 200 || httpCode == 201)) {
      Serial.printf("[FIREBASE] False-alarm PATCH OK (HTTP %d)\n", httpCode);
      return true;
    }

    Serial.printf("[FIREBASE] False-alarm PATCH failed (code=%d attempt=%d)\n",
                  httpCode, attempt);
    const bool retryable =
        !got || httpCode == 715 || httpCode == 706 || httpCode == 709 ||
        httpCode == 710 || httpCode == 711 || httpCode < 0 ||
        (httpCode >= 500 && httpCode < 600);
    if (attempt < kMaxAttempts && retryable) {
      recoverAppNetworkForHttps(httpCode);
      delay(400 * attempt);
      continue;
    }
    return false;
  }
  return false;
}

// Hold ≥3s while SOS ACTIVE: convert the same Firestore alert to false_alarm.
void cancelActiveSosAsFalseAlarm(const char* source) {
  restoreActiveAlertFromNvs();
  if (activeAlertDocId.length() == 0) {
    activeAlertDocId = "LATEST";  // parent resolves newest ACTIVE for this device
  }
  sosSessionActive = true;
  if (emergencyAlertBusy) {
    pendingFalseAlarmSync = true;
    falseAlarmCancelPending = true;
    sosCancelRequested = true;
    Serial.println("[BUTTON] FALSE_ALARM cancel deferred — alert busy.");
    return;
  }

  emergencyAlertBusy = true;
  Serial.printf("\n[BUTTON] Cancelling ACTIVE alert → FALSE_ALARM (%s)\n",
                source ? source : "unknown");
  Serial.printf("[BUTTON] Target alert id=%s\n", activeAlertDocId.c_str());

  pauseMicrophoneForAlert();
  String atResp;
  for (int i = 0; i < 3; i++) {
    if (sendATCommand("AT", atResp, 500)) break;
    delay(80);
  }

  lastSmsSubmissionStatus = "cancelled_false_alarm_hold";
  lastVoiceKeyword = "BUTTON_FALSE_ALARM_CANCEL";

  const String docId = activeAlertDocId;
  // 1) Signal devices/{id} so Parent app can force the card update (reliable path).
  bool signaled = signalDeviceFalseAlarmCancel(docId);
  // 2) Also PATCH the alert doc directly when modem HTTPS allows (skip LATEST).
  bool patched = false;
  if (docId != "LATEST") {
    patched = patchFalseAlarmToFirestore(docId);
  }
  bool ok = signaled || patched;
  if (ok) {
    pendingFalseAlarmSync = false;
    sosSessionActive = false;
    sosCancelRequested = false;
    falseAlarmCancelPending = false;
    clearActiveAlertFromNvs();
    Serial.printf(
        "[FIREBASE] FALSE_ALARM applied id=%s (deviceSignal=%d alertPatch=%d)\n",
        docId.c_str(), signaled ? 1 : 0, patched ? 1 : 0);
    activeAlertDocId = "";
  } else {
    pendingFalseAlarmSync = true;
    sosCancelRequested = true;
    falseAlarmCancelPending = true;
    Serial.println(
        "[FIREBASE] FALSE_ALARM cancel failed — will retry; id kept in NVS.");
  }

  recoverMicrophoneListening();
  emergencyAlertBusy = false;
  Serial.println(
      "[BUTTON] Ready — short = SOS, hold ≥3s on ACTIVE = convert to false alarm.");
}

// Main Emergency Dispatcher Routine (Button Press or Voice 'HELP')
// Physical SOS and voice HELP share this single path — same contacts, SMS, Firebase.
void triggerEmergencyAlertProcess(const String& triggerSource) {
  // Hard concurrency guard: never start a second SMS/Firebase process while one runs.
  if (emergencyAlertBusy) {
    Serial.printf("[ALERT] Ignored duplicate trigger (%s) — alert already processing.\n",
                  triggerSource.c_str());
    return;
  }
  emergencyAlertBusy = true;
  pendingFalseAlarmSync = false;
  falseAlarmCancelPending = false;
  sosCancelRequested = false;
  activeAlertDocId = String(DEVICE_ID);
  activeAlertDocId += "_";
  activeAlertDocId += String(millis());
  sosSessionActive = true;  // allow 3s hold to PATCH this same alert to false_alarm
  voiceDiagT7 = millis();

  const bool fromVoice = (triggerSource == "voice_help");
  const char* sourceLabel = fromVoice ? "VOICE" : "BUTTON";
  Serial.printf("\n[SOS] Trigger source: %s\n", sourceLabel);
  Serial.printf("[SOS] Device ID: %s\n", DEVICE_ID);
  Serial.printf("[SOS] Event ID: %s (hold 3s to cancel as false alarm)\n",
                activeAlertDocId.c_str());
  if (fromVoice) {
    Serial.println("[VOICE] HELP recognized.");
    Serial.println("[VOICE] Recognition confirmed.");
    Serial.println("[SOS] Calling centralized SOS handler.");
    if (voiceDiagT6 > 0 && voiceDiagT7 >= voiceDiagT6) {
      Serial.printf("[VOICE][LATENCY] T6->T7 SOS activate=%lums after confirm\n",
                    voiceDiagT7 - voiceDiagT6);
    }
  }
  Serial.println("[SOS] Using active device configuration.");
  Serial.printf("[SOS] Config version: %ld\n", dynamicConfigVersion);

  pauseMicrophoneForAlert();
  lastSmsSubmissionStatus = "none";

  String atResp;
  bool modemOk = false;
  for (int i = 0; i < 3; i++) {
    if (sendATCommand("AT", atResp, 500)) { modemOk = true; break; }
    delay(80);
  }
  if (!modemOk) {
    Serial.println("[ALERT] Modem UART weak — trying SMS anyway.");
  }

  if (dynamicParentPhone.length() == 0 && dynamicGuardianPhonesCsv.length() == 0) {
    Serial.println("[SOS] No RAM recipients — attempting one Firestore config pull...");
    fetchDeviceConfig();
  }
  if (dynamicParentPhone.length() == 0 && dynamicGuardianPhonesCsv.length() == 0) {
    Serial.println("[SOS] WARNING: No valid primary recipient. SMS will be skipped.");
    Serial.println("[SOS] Fix: Parent → Devices → SOS SMS, then CFGSYNC / TESTSMS.");
  } else {
    Serial.printf("[SOS] Active primary: %s\n",
                  maskPhoneForLog(dynamicParentPhone).c_str());
    Serial.printf("[SOS] Active csv set: %s\n",
                  dynamicGuardianPhonesCsv.length() ? "yes" : "no");
  }

  pendingEmergencySMSCoordinateUpdate = false;
  pendingUpdateTriggerType = triggerSource;

  double lat = 0.0;
  double lon = 0.0;
  processGPSStream();
  if (globalHasGPSFix && isValidLatLon(globalCurrentLat, globalCurrentLon) &&
      gpsFixAgeMs() <= GPS_FRESH_MAX_MS) {
    lat = globalCurrentLat;
    lon = globalCurrentLon;
    globalLocationSource = "FRESH_GPS";
    Serial.println("[ALERT] Using fresh cached GPS for fast SMS.");
  } else {
    Serial.println("[ALERT] Acquiring live GPS for SOS (no stale LBS shortcut)...");
    getGPSLocation(lat, lon);
  }

  if (isValidLatLon(lat, lon)) {
    Serial.printf("[ALERT] Coordinates: %.6f, %.6f\n", lat, lon);
    Serial.printf("[ALERT] Location source: %s\n", globalLocationSource.c_str());
  } else {
    Serial.println("[ALERT] Coordinates: unavailable");
    Serial.println("[ALERT] Location source: none");
  }

  serviceSosButtons();

  // Firebase BEFORE SMS so Parent Alerts updates sooner (was late after SMS+HTTPS).
  // If user already held 3s during GPS, create directly as false_alarm (same doc id).
  delay(50);
  flushModemBuffer();
  const bool cancelBeforeUpload = sosCancelRequested || falseAlarmCancelPending;
  bool firebaseSent = false;
  if (cancelBeforeUpload) {
    Serial.println(
        "[SOS] FALSE_ALARM cancel before upload — writing false_alarm (no SMS).");
    lastSmsSubmissionStatus = "not_sent_false_alarm_cancel";
    firebaseSent =
        triggerFirebaseAlert(lat, lon, "button_false_alarm", "false_alarm");
    Serial.println(firebaseSent ? "[ALERT] FALSE_ALARM uploaded."
                                : "[ALERT] FALSE_ALARM upload failed.");
    if (firebaseSent) {
      sosSessionActive = false;
      sosCancelRequested = false;
      falseAlarmCancelPending = false;
      pendingFalseAlarmSync = false;
      clearActiveAlertFromNvs();
      activeAlertDocId = "";
    } else {
      pendingFalseAlarmSync = true;
    }
  } else {
    firebaseSent = triggerFirebaseAlert(lat, lon, triggerSource, "active");
    Serial.println(firebaseSent ? "[ALERT] Firebase uploaded."
                                : "[ALERT] Firebase failed.");
    if (firebaseSent && activeAlertDocId.length() > 0) {
      saveActiveAlertToNvs();
    }

    // Hold during HTTPS: convert the SAME alert immediately (do not wait for loop).
    serviceSosButtons();
    if ((sosCancelRequested || falseAlarmCancelPending) &&
        activeAlertDocId.length() > 0) {
      Serial.println(
          "[SOS] FALSE_ALARM cancel after upload — applying now.");
      if (firebaseSent) {
        bool signaled = signalDeviceFalseAlarmCancel(activeAlertDocId);
        bool patched = patchFalseAlarmToFirestore(activeAlertDocId);
        if (signaled || patched) {
          sosSessionActive = false;
          sosCancelRequested = false;
          falseAlarmCancelPending = false;
          pendingFalseAlarmSync = false;
          clearActiveAlertFromNvs();
          Serial.printf("[FIREBASE] ACTIVE→FALSE_ALARM id=%s\n",
                        activeAlertDocId.c_str());
          activeAlertDocId = "";
        } else {
          pendingFalseAlarmSync = true;
          falseAlarmCancelPending = true;
          Serial.println("[FIREBASE] FALSE_ALARM cancel failed — will retry.");
        }
      }
    } else {
      // Still an emergency — send guardian SMS after parent alert is in Firestore.
      Serial.println("[SMS] Dispatching emergency messages.");
      voiceDiagT8 = millis();
      unsigned long t0 = millis();
      bool smsSent = sendSMSAlert(lat, lon, triggerSource);
      voiceDiagT9 = millis();
      Serial.printf(
          "[SOS] SMS dispatch %s in %lu ms (carrier accept ≠ handset delivery)\n",
          smsSent ? "OK" : "FAIL", millis() - t0);
      if (triggerSource == "voice_help" && voiceDiagT7 > 0 &&
          voiceDiagT9 >= voiceDiagT7) {
        Serial.printf(
            "[VOICE][LATENCY] T7->T8 SMS start=%lums | T8->T9 SMS done=%lums | "
            "T1->T7 voice-to-SOS=%lums | T7->T9 SOS-to-SMS=%lums\n",
            (voiceDiagT8 > voiceDiagT7) ? (voiceDiagT8 - voiceDiagT7) : 0UL,
            (voiceDiagT9 > voiceDiagT8) ? (voiceDiagT9 - voiceDiagT8) : 0UL,
            (voiceDiagT1 > 0 && voiceDiagT7 >= voiceDiagT1)
                ? (voiceDiagT7 - voiceDiagT1)
                : 0UL,
            voiceDiagT9 - voiceDiagT7);
      }

      // Hold during/after SMS can still convert the card.
      serviceSosButtons();
      if ((sosCancelRequested || falseAlarmCancelPending) &&
          activeAlertDocId.length() > 0 && firebaseSent) {
        Serial.println(
            "[SOS] FALSE_ALARM cancel after SMS — PATCHing same alert now.");
        bool signaled = signalDeviceFalseAlarmCancel(activeAlertDocId);
        bool patched = patchFalseAlarmToFirestore(activeAlertDocId);
        if (signaled || patched) {
          sosSessionActive = false;
          sosCancelRequested = false;
          falseAlarmCancelPending = false;
          pendingFalseAlarmSync = false;
          clearActiveAlertFromNvs();
          Serial.printf("[FIREBASE] ACTIVE→FALSE_ALARM id=%s\n",
                        activeAlertDocId.c_str());
          activeAlertDocId = "";
        } else {
          pendingFalseAlarmSync = true;
          falseAlarmCancelPending = true;
        }
      }
    }
  }

  if (firebaseSent && isValidLatLon(lat, lon) && sosSessionActive) {
    syncDeviceCoordinatesToFirestore(lat, lon);
  }

  if (sosSessionActive && globalLocationSource != "FRESH_GPS" &&
      globalLocationSource != "device_gps") {
    pendingEmergencySMSCoordinateUpdate = true;
    Serial.println("[GPS] Will refresh Firebase if a fresher satellite fix arrives.");
  }

  if (triggerSource == "voice_help") {
    Serial.println("[SMS] Emergency path done.");
  }

  lastVoiceTriggerTime = millis();
  voiceDetectorArmed = false;
  voiceKeywordCurrentlyActive = false;
  voiceSliceWasQuiet = true;
  voiceQuietStreak = 0;
  voiceFreshQuietStreak = 0;
  voiceRearmGraceUntilMs = 0;
  voiceFreshUtteranceRequired = true;
  voiceSawQuietSinceArm = false;
  voiceDiagT1 = voiceDiagT2 = voiceDiagT3 = voiceDiagT4 = 0;
  voiceDiagT5 = voiceDiagT6 = voiceDiagT7 = voiceDiagT8 = voiceDiagT9 = 0;
  recoverMicrophoneListening();
  Serial.printf("[VOICE] Mic restarted. Voice SOS locked for %lu s + quiet, then fresh HELP.\n",
                VOICE_COOLDOWN_MS / 1000UL);
  if (sosSessionActive) {
    Serial.printf(
        "[SOS] Session ACTIVE id=%s — hold button 3s to convert to FALSE_ALARM.\n",
        activeAlertDocId.c_str());
  }
  emergencyAlertBusy = false;
}

