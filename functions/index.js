const functions = require("firebase-functions");
const admin = require("firebase-admin");

admin.initializeApp();

exports.updateUserPassword = functions.https.onCall(async (data, context) => {
  // Ensure the caller is authenticated
  if (!context.auth) {
    throw new functions.https.HttpsError(
      "unauthenticated",
      "The function must be called while authenticated."
    );
  }

  // Verify the caller is an admin by checking Firestore
  const callerUid = context.auth.uid;
  const userDoc = await admin
    .firestore()
    .collection("users")
    .doc(callerUid)
    .get();

  if (!userDoc.exists || userDoc.data().role !== "admin") {
    throw new functions.https.HttpsError(
      "permission-denied",
      "Only administrators can change passwords."
    );
  }

  const { uid, newPassword } = data;

  if (!uid || typeof uid !== "string") {
    throw new functions.https.HttpsError(
      "invalid-argument",
      "A valid 'uid' string is required."
    );
  }

  if (!newPassword || typeof newPassword !== "string" || newPassword.length < 6) {
    throw new functions.https.HttpsError(
      "invalid-argument",
      "A valid 'newPassword' of at least 6 characters is required."
    );
  }

  try {
    await admin.auth().updateUser(uid, { password: newPassword });
    return { success: true, message: "Password updated successfully." };
  } catch (error) {
    console.error("Error updating user password:", error);
    throw new functions.https.HttpsError(
      "internal",
      "Failed to update user password: " + error.message
    );
  }
});

// Helper function to query Speech-to-Text API and transcribe audio clip
async function verifyVoiceDistressSpeech(base64Audio) {
  if (!base64Audio || typeof base64Audio !== "string") {
    return { isDistress: true, transcript: "(No audio content)", confidence: 0 };
  }

  let cleanBase64 = base64Audio;
  if (cleanBase64.includes("base64,")) {
    cleanBase64 = cleanBase64.split("base64,")[1];
  }

  // Strip WAV 44-byte header if present to extract raw 16-bit PCM (LINEAR16) payload
  let pcmContent = cleanBase64;
  try {
    const rawBuffer = Buffer.from(cleanBase64, "base64");
    if (rawBuffer.length > 44 && rawBuffer.toString("ascii", 0, 4) === "RIFF") {
      pcmContent = rawBuffer.subarray(44).toString("base64");
    }
  } catch (e) {
    console.error("WAV header strip error:", e);
  }

  const apiKey = process.env.FIREBASE_API_KEY || process.env.SPEECH_API_KEY;

  if (apiKey) {
    try {
      const response = await fetch(`https://speech.googleapis.com/v1/speech:recognize?key=${apiKey}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          config: {
            encoding: "LINEAR16",
            sampleRateHertz: 8000,
            languageCode: "en-US",
            alternativeLanguageCodes: ["tl-PH"],
            speechContexts: [
              {
                phrases: ["help", "help me", "sos", "emergency", "save me", "tulong", "tabang"],
                boost: 20.0
              }
            ]
          },
          audio: {
            content: pcmContent
          }
        })
      });

      if (response.ok) {
        const resultJson = await response.json();
        let fullTranscript = "";
        let maxConfidence = 0;

        if (resultJson.results && resultJson.results.length > 0) {
          for (const res of resultJson.results) {
            if (res.alternatives && res.alternatives.length > 0) {
              const alt = res.alternatives[0];
              fullTranscript += " " + (alt.transcript || "");
              if (alt.confidence > maxConfidence) {
                maxConfidence = alt.confidence;
              }
            }
          }
        }

        fullTranscript = fullTranscript.trim().toLowerCase();
        console.log(`[SPEECH AI] Transcription: "${fullTranscript}" (Confidence: ${maxConfidence})`);

        const emergencyKeywords = ["help", "sos", "emergency", "save", "tulong", "tabang", "distress", "stop"];
        const containsDistress = emergencyKeywords.some(word => fullTranscript.includes(word));

        return {
          isDistress: containsDistress,
          transcript: fullTranscript || "(No text recognized)",
          confidence: maxConfidence
        };
      } else {
        const errText = await response.text();
        console.warn(`Speech API non-200 response (${response.status}): ${errText}`);
      }
    } catch (err) {
      console.error("Error calling Cloud Speech-to-Text API:", err);
    }
  }

  // Default fallback if API Key is not set or network unreachable
  return {
    isDistress: true,
    transcript: "(Speech AI API lock-in active - pending API key)",
    confidence: 1.0
  };
}

function normalizeGuardianPhone(raw) {
  const cleaned = String(raw || "").trim().replace(/[\s\-().]/g, "");
  if (!cleaned) return "";
  let normalized = cleaned;
  if (cleaned.startsWith("+6309") && cleaned.length === 14) {
    normalized = `+63${cleaned.substring(4)}`;
  } else if (cleaned.startsWith("+639") && cleaned.length === 13) {
    normalized = cleaned;
  } else if (cleaned.startsWith("+63") && cleaned.length === 13) {
    normalized = cleaned;
  } else if (cleaned.startsWith("09") && cleaned.length === 11) {
    normalized = `+63${cleaned.substring(1)}`;
  } else if (cleaned.startsWith("639") && cleaned.length === 12) {
    normalized = `+${cleaned}`;
  } else if (cleaned.startsWith("9") && cleaned.length === 10) {
    normalized = `+63${cleaned}`;
  } else if (cleaned.startsWith("+")) {
    normalized = cleaned;
  }
  return normalized;
}

function isValidGuardianPhone(raw) {
  // Strict Philippine mobile: +639XXXXXXXXX
  return /^\+639\d{9}$/.test(normalizeGuardianPhone(raw));
}

function parsePhoneCsv(value) {
  return String(value || "")
    .split(/[,;]/)
    .map((part) => part.trim())
    .filter((part) => part.length > 0);
}

/**
 * Load devices/{deviceId} (doc id or deviceId field). Returns null if missing.
 */
async function resolveDeviceDoc(deviceId) {
  const cleaned = String(deviceId || "").trim();
  if (!cleaned) return null;
  const db = admin.firestore();
  const direct = await db.collection("devices").doc(cleaned).get();
  if (direct.exists) {
    return {id: direct.id, data: direct.data() || {}};
  }
  const byField = await db.collection("devices")
    .where("deviceId", "==", cleaned)
    .limit(1)
    .get();
  if (!byField.empty) {
    return {id: byField.docs[0].id, data: byField.docs[0].data() || {}};
  }
  return null;
}

function isDeviceInactive(deviceData) {
  if (!deviceData) return true;
  const status = String(deviceData.status || "active").toLowerCase();
  return status === "inactive" || status === "deleted" || deviceData.isActive === false;
}

/**
 * SOS/HELP SMS recipients — ONLY the numbers saved in Parent → Devices → SOS SMS
 * (primaryEmergencyMobile + optional secondary). Never device SIM, legacy
 * guardianPhones arrays, student guardian lists, or parent_student_links phones.
 */
function collectDeviceSosSmsPhones(deviceData) {
  const phones = [];
  const seen = new Set();
  const add = (raw) => {
    const normalized = normalizeGuardianPhone(raw);
    if (!isValidGuardianPhone(raw) || seen.has(normalized) || phones.length >= 2) {
      return;
    }
    seen.add(normalized);
    phones.push(String(raw).trim());
  };
  if (!deviceData) return phones;
  const primary = String(
    deviceData.primaryEmergencyMobile ||
    deviceData.parentPhoneNumber ||
    deviceData.guardianMobileNumber ||
    ""
  ).trim();
  const secondary = String(
    deviceData.secondaryEmergencyMobile ||
    deviceData.secondaryGuardianMobileNumber ||
    ""
  ).trim();
  add(primary);
  add(secondary);
  // Fallback only when explicit SOS fields are empty — still max 2, CSV from SOS form.
  if (phones.length === 0) {
    parsePhoneCsv(deviceData.guardianPhonesCsv).slice(0, 2).forEach(add);
  }
  return phones;
}

/**
 * Resolve in-app audience + SOS SMS phones for an alert.
 * SMS phones are device SOS-form only; UIDs remain for parent app notifications.
 */
async function resolveGuardianAudience(studentUid, alertData, deviceId) {
  const db = admin.firestore();
  const contacts = [];
  const phones = [];
  const seenPhones = new Set();
  const recipientUids = [];
  const seenUids = new Set();
  let primaryParentUid = String((alertData && alertData.parentUid) || "").trim();
  let primaryParentPhone = String((alertData && alertData.parentPhoneNumber) || "").trim();
  let resolvedStudentUid = String(studentUid || "").trim();
  const resolvedDeviceId = String(
    deviceId || (alertData && alertData.deviceId) || ""
  ).trim();

  const addPhone = (raw) => {
    const normalized = normalizeGuardianPhone(raw);
    if (!isValidGuardianPhone(raw) || seenPhones.has(normalized) || phones.length >= 2) {
      return;
    }
    seenPhones.add(normalized);
    phones.push(String(raw).trim());
  };
  const addUid = (uid) => {
    const cleaned = String(uid || "").trim();
    if (!cleaned || seenUids.has(cleaned)) return;
    seenUids.add(cleaned);
    recipientUids.push(cleaned);
  };

  // Device registry: SOS SMS numbers come only from this device's SOS form fields.
  if (resolvedDeviceId) {
    const device = await resolveDeviceDoc(resolvedDeviceId);
    if (device && !isDeviceInactive(device.data)) {
      const d = device.data;
      if (!resolvedStudentUid) {
        resolvedStudentUid = String(d.studentUid || "").trim();
      }
      if (!primaryParentUid) {
        primaryParentUid = String(d.parentUid || "").trim();
      }
      const sosPhones = collectDeviceSosSmsPhones(d);
      sosPhones.forEach(addPhone);
      if (!primaryParentPhone && sosPhones.length > 0) {
        primaryParentPhone = sosPhones[0];
      }

      const assignSnap = await db.collection("parent_device_assignments")
        .where("deviceId", "==", resolvedDeviceId)
        .limit(25)
        .get();
      assignSnap.forEach((doc) => {
        const a = doc.data() || {};
        const status = String(a.registrationStatus || "").toLowerCase();
        const active = a.isActive === true ||
          status === "active" ||
          status === "approved" ||
          status === "pending" ||
          status === "removal_pending";
        if (!active) return;
        const parentUid = String(a.parentUid || "").trim();
        const childName = String(a.childName || a.studentName || "Child").trim();
        addUid(parentUid);
        // If device SOS fields were empty, use assignment SOS form fields only.
        if (phones.length === 0) {
          collectDeviceSosSmsPhones(a).forEach(addPhone);
        }
        if (!primaryParentUid && parentUid) {
          primaryParentUid = parentUid;
          if (!primaryParentPhone && phones.length > 0) {
            primaryParentPhone = phones[0];
          }
        }
        if (parentUid) {
          contacts.push({
            id: `assignment:${doc.id}`,
            name: childName ? `Parent of ${childName}` : "Parent",
            phoneNumber: phones[0] || "",
            phoneNormalized: normalizeGuardianPhone(phones[0] || ""),
            relationship: "Parent",
            parentUid,
            source: "parent_device_assignment",
          });
        }
      });
    }
  }

  addUid(primaryParentUid);
  // Do NOT pull SMS numbers from alert.guardianPhones, student guardians, or
  // parent_student_links — those caused extra unrelated handsets to get SOS texts.
  if (Array.isArray(alertData && alertData.recipientUids)) {
    alertData.recipientUids.forEach(addUid);
  }

  if (resolvedStudentUid) {
    const linkSnap = await db.collection("parent_student_links")
      .where("studentUid", "==", resolvedStudentUid)
      .limit(50)
      .get();
    const acceptedLinks = linkSnap.docs
      .map((doc) => ({doc, data: doc.data() || {}}))
      .filter(({data}) => String(data.status || "accepted").toLowerCase() === "accepted")
      .sort((a, b) => {
        const aTs = (a.data.updatedAt && a.data.updatedAt.toMillis)
          ? a.data.updatedAt.toMillis()
          : ((a.data.linkedAt && a.data.linkedAt.toMillis) ? a.data.linkedAt.toMillis() : 0);
        const bTs = (b.data.updatedAt && b.data.updatedAt.toMillis)
          ? b.data.updatedAt.toMillis()
          : ((b.data.linkedAt && b.data.linkedAt.toMillis) ? b.data.linkedAt.toMillis() : 0);
        return bTs - aTs;
      });
    acceptedLinks.forEach(({data}) => {
      const parentUid = String(data.parentUid || "").trim();
      const parentName = String(data.parentName || "Parent").trim() || "Parent";
      addUid(parentUid);
      if (!primaryParentUid && parentUid) {
        primaryParentUid = parentUid;
      }
      contacts.push({
        id: `parent:${parentUid}`,
        name: parentName,
        phoneNumber: primaryParentPhone || "",
        phoneNormalized: normalizeGuardianPhone(primaryParentPhone || ""),
        relationship: "Parent",
        parentUid,
        source: "parent_link",
      });
    });
  }

  return {
    contacts,
    phones,
    phonesCsv: phones.join(","),
    recipientUids,
    primaryParentUid,
    primaryParentPhone: primaryParentPhone || (phones[0] || ""),
    studentUid: resolvedStudentUid,
    deviceId: resolvedDeviceId,
  };
}

async function logGuardianSms(phone, message, status, extra) {
  await admin.firestore().collection("sms_logs").add({
    phoneNumber: phone,
    message,
    status,
    error: (extra && extra.error) || "",
    providerStatusCode: extra && extra.providerStatusCode ? extra.providerStatusCode : null,
    providerResponse: (extra && extra.providerResponse) || "",
    triggeredBy: "emergency_broadcast",
    alertId: (extra && extra.alertId) || "",
    timestamp: admin.firestore.FieldValue.serverTimestamp(),
  });
}

async function sendGuardianSmsBatch(phones, message, alertId) {
  const endpoint = process.env.SMS_GATEWAY_ENDPOINT || "";
  const apiKey = process.env.SMS_GATEWAY_API_KEY || "";
  const sender = process.env.SMS_GATEWAY_SENDER || "SAFEWALK";
  if (!endpoint || !apiKey) {
    for (const phone of phones) {
      await logGuardianSms(phone, message, "not_configured", {
        alertId,
        error: "SMS gateway configuration is missing.",
      });
    }
    return {status: "not_configured", sent: 0, failed: phones.length};
  }

  const outcomes = await Promise.all(phones.map(async (phone) => {
    try {
      const response = await fetch(endpoint, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: `Bearer ${apiKey}`,
        },
        body: JSON.stringify({to: phone, message, sender}),
      });
      const body = await response.text();
      const success = response.status >= 200 && response.status < 300;
      await logGuardianSms(phone, message, success ? "sent" : "failed", {
        alertId,
        providerStatusCode: response.status,
        providerResponse: body,
        error: success ? "" : `SMS send failed (${response.status})`,
      });
      return success;
    } catch (error) {
      await logGuardianSms(phone, message, "failed", {
        alertId,
        error: error.message || String(error),
      });
      return false;
    }
  }));

  const sent = outcomes.filter(Boolean).length;
  const failed = outcomes.length - sent;
  return {
    status: sent === 0 ? "failed" : failed === 0 ? "sent" : "partial",
    sent,
    failed,
  };
}

async function syncGuardianCsvToDevices(studentUid, deviceId, phonesCsv, primary) {
  const db = admin.firestore();
  const patch = {
    guardianPhonesCsv: phonesCsv,
    guardiansUpdatedAt: admin.firestore.FieldValue.serverTimestamp(),
  };
  if (primary.primaryParentUid) patch.parentUid = primary.primaryParentUid;
  if (primary.primaryParentPhone) patch.parentPhoneNumber = primary.primaryParentPhone;

  const refs = new Map();
  if (studentUid) {
    const snap = await db.collection("devices").where("studentUid", "==", studentUid).get();
    snap.forEach((doc) => refs.set(doc.id, doc.ref));
  }
  if (deviceId) {
    const directSnap = await db.collection("devices").doc(deviceId).get();
    if (directSnap.exists) refs.set(directSnap.id, directSnap.ref);
    const byField = await db.collection("devices").where("deviceId", "==", deviceId).limit(5).get();
    byField.forEach((doc) => refs.set(doc.id, doc.ref));
  }
  if (refs.size === 0) return;
  const batch = db.batch();
  refs.forEach((ref) => batch.set(ref, patch, {merge: true}));
  await batch.commit();
}

async function broadcastAlertToGuardians(snapshot, data, alertId) {
  const studentUid = String((data && (data.studentUid || data.uid)) || "").trim();
  const deviceId = String((data && data.deviceId) || "").trim();
  const audience = await resolveGuardianAudience(studentUid, data || {}, deviceId);
  const patch = {
    guardianContacts: audience.contacts,
    guardianPhones: audience.phones,
    guardianPhonesCsv: audience.phonesCsv,
    recipientUids: audience.recipientUids,
    notifiedGuardianCount: audience.phones.length,
  };
  if (!data.parentUid && audience.primaryParentUid) {
    patch.parentUid = audience.primaryParentUid;
    patch.parentPhoneNumber = audience.primaryParentPhone;
  }
  if (!data.studentUid && audience.studentUid) {
    patch.studentUid = audience.studentUid;
  }
  if (deviceId) {
    patch.deviceId = deviceId;
  }

  const covered = new Set();
  const smsStatus = String(data.smsSubmissionStatus || "").toLowerCase();
  // Only treat handset-confirmed device SMS as covered. Carrier "submitted"
  // often never reaches the phone — cloud gateway should still try when configured.
  const deviceAlreadySent = data.triggeredBy === "iot_device" &&
    smsStatus === "delivered";
  if (deviceAlreadySent) {
    const parentPhone = normalizeGuardianPhone(data.parentPhoneNumber);
    if (parentPhone) covered.add(parentPhone);
    parsePhoneCsv(data.guardianPhonesCsv).forEach((phone) => {
      const normalized = normalizeGuardianPhone(phone);
      if (normalized) covered.add(normalized);
    });
  }

  const phonesToSend = data.clientHandlesSms === true
    ? []
    : audience.phones.filter((phone) => !covered.has(normalizeGuardianPhone(phone)));

  if (data.clientHandlesSms === true) {
    await snapshot.ref.set(patch, {merge: true});
  } else if (phonesToSend.length === 0) {
    patch.broadcastStatus = deviceAlreadySent ? "device_sms" : "no_recipients";
    patch.broadcastAt = admin.firestore.FieldValue.serverTimestamp();
    await snapshot.ref.set(patch, {merge: true});
  } else {
    const studentName = String(data.fullName || "A SafeWalk student");
    const location = String(data.location || "location pending");
    const lat = (data && typeof data.latitude === "number") ? data.latitude
      : (data && data.coordinates && typeof data.coordinates.latitude === "number"
        ? data.coordinates.latitude : null);
    const lng = (data && typeof data.longitude === "number") ? data.longitude
      : (data && data.coordinates && typeof data.coordinates.longitude === "number"
        ? data.coordinates.longitude : null);
    let message = `EMERGENCY ALERT: ${studentName} needs help. Location: ${location}`;
    if (lat != null && lng != null && (Math.abs(lat) > 0.0001 || Math.abs(lng) > 0.0001)) {
      message += ` Live map: https://maps.google.com/?q=${lat.toFixed(6)},${lng.toFixed(6)}`;
    }
    const result = await sendGuardianSmsBatch(phonesToSend, message, alertId);
    patch.broadcastStatus = deviceAlreadySent && result.status !== "sent"
      ? `device_sms_${result.status}`
      : result.status;
    patch.notifiedGuardianCount = (deviceAlreadySent ? audience.phones.length - phonesToSend.length : 0) + result.sent;
    patch.broadcastFailedCount = result.failed;
    patch.broadcastAt = admin.firestore.FieldValue.serverTimestamp();
    await snapshot.ref.set(patch, {merge: true});
  }

  await syncGuardianCsvToDevices(
    studentUid,
    String(data.deviceId || ""),
    audience.phonesCsv,
    audience
  );
}

// Automatically update device live location & run Speech AI verification when an emergency alert is triggered
exports.onEmergencyAlertCreated = functions.firestore
  .document("emergency_alerts/{alertId}")
  .onCreate(async (snapshot, context) => {
    const alertId = context.params.alertId;
    const data = snapshot.data();
    if (!data) return null;

    const deviceId = String(data.deviceId || "").trim();
    const alertUpdate = {};

    // Reject alerts from soft-deactivated registry devices (isolation).
    if (deviceId) {
      const device = await resolveDeviceDoc(deviceId);
      if (device && isDeviceInactive(device.data)) {
        console.warn(
          `Rejecting alert ${alertId}: device ${deviceId} is inactive`
        );
        await snapshot.ref.set({
          status: "cancelled_device_inactive",
          verificationMessage:
            "Alert suppressed because the device is deactivated in the registry.",
          cancelledAt: admin.firestore.FieldValue.serverTimestamp(),
        }, {merge: true});
        return null;
      }
      // Enrich alert with registry parent/student so dashboards route correctly.
      if (device) {
        const enrich = {};
        const dParent = String(device.data.parentUid || "").trim();
        const dPhone = String(
          device.data.parentPhoneNumber ||
          device.data.primaryEmergencyMobile ||
          device.data.guardianMobileNumber ||
          ""
        ).trim();
        const dCsv = String(device.data.guardianPhonesCsv || "").trim();
        const dStudent = String(device.data.studentUid || "").trim();
        const dChild = String(
          device.data.childName || device.data.studentName || ""
        ).trim();
        if (!data.parentUid && dParent) enrich.parentUid = dParent;
        if (!data.parentPhoneNumber && dPhone) enrich.parentPhoneNumber = dPhone;
        if (!data.guardianPhonesCsv && dCsv) enrich.guardianPhonesCsv = dCsv;
        if (!data.studentUid && dStudent) enrich.studentUid = dStudent;
        if (!data.fullName && dChild) enrich.fullName = dChild;
        if (!data.deviceId) enrich.deviceId = deviceId;
        if (Object.keys(enrich).length > 0) {
          Object.assign(data, enrich);
          await snapshot.ref.set(enrich, {merge: true});
        }
      }
    }

    // Voice SOS: activate immediately so parents are not blocked on Speech API RTT.
    // Edge Impulse already confirmed HELP on-device for iot_device triggers.
    // Cloud STT runs afterward and can cancel false positives.
    const isVoiceHelp = data.type === "voice_help";
    const hasAudioClip = Boolean(data.audioClip);
    const alreadyDeviceConfirmed = String(data.triggeredBy || "") === "iot_device" ||
      String(data.speechPreVerified || "").toLowerCase() === "true";

    if (isVoiceHelp) {
      alertUpdate.status = "active";
      alertUpdate.verificationMessage = alreadyDeviceConfirmed
        ? "Activated from on-device HELP confirmation; cloud speech check running."
        : "Voice SOS activated pending cloud speech verification.";
      await snapshot.ref.update(alertUpdate);
    }

    const isAlertActive = (alertUpdate.status === "active" || data.status === "active" || data.type !== "voice_help");

    if (deviceId && isAlertActive) {
      const deviceUpdate = {};
      const coordLat = data.coordinates && typeof data.coordinates.latitude === "number"
        ? data.coordinates.latitude
        : (typeof data.latitude === "number" ? data.latitude : 0);
      const coordLng = data.coordinates && typeof data.coordinates.longitude === "number"
        ? data.coordinates.longitude
        : (typeof data.longitude === "number" ? data.longitude : 0);
      const hasValidAlertCoords =
        (Math.abs(coordLat) > 0.0001 || Math.abs(coordLng) > 0.0001) &&
        Math.abs(coordLat) <= 90 &&
        Math.abs(coordLng) <= 180;

      const locationSource = String(data.locationSource || "").toLowerCase();
      // Firmware emits FRESH_GPS / LBS_APPROXIMATE; app also uses device_gps / device_lbs.
      const isFreshDeviceGps =
        locationSource === "device_gps" ||
        locationSource === "fresh_gps" ||
        locationSource === "gps";
      const approximateDeviceFix =
        locationSource === "device_lbs" ||
        locationSource === "lbs_approximate" ||
        locationSource === "last_known";
      const sentByDevice =
        data.triggeredBy === "iot_device" ||
        isFreshDeviceGps ||
        approximateDeviceFix ||
        locationSource === "last_known";

      // For approximate LilyGo LBS pins, prefer the linked student's phone GPS.
      const studentUid = String(data.studentUid || data.uid || "").trim();
      if (
        sentByDevice &&
        approximateDeviceFix &&
        studentUid &&
        studentUid !== deviceId
      ) {
        try {
          const userSnap = await admin.firestore().collection("users").doc(studentUid).get();
          const userData = userSnap.exists ? userSnap.data() : null;
          const userCoords = userData && userData.coordinates;
          const phoneLat = userCoords && typeof userCoords.latitude === "number"
            ? userCoords.latitude
            : (userData && typeof userData.latitude === "number" ? userData.latitude : 0);
          const phoneLng = userCoords && typeof userCoords.longitude === "number"
            ? userCoords.longitude
            : (userData && typeof userData.longitude === "number" ? userData.longitude : 0);
          const phoneValid =
            (Math.abs(phoneLat) > 0.0001 || Math.abs(phoneLng) > 0.0001) &&
            Math.abs(phoneLat) <= 90 &&
            Math.abs(phoneLng) <= 180 &&
            !(Math.abs(phoneLat - 14.5995) < 0.005 && Math.abs(phoneLng - 120.9842) < 0.005);
          const phoneUpdatedAt = userData &&
            (userData.lastGpsUpdate || userData.lastLocationUpdate);
          const phoneAgeMs = phoneUpdatedAt && phoneUpdatedAt.toDate
            ? (Date.now() - phoneUpdatedAt.toDate().getTime())
            : Number.POSITIVE_INFINITY;
          if (phoneValid && phoneAgeMs <= 5 * 60 * 1000) {
            const phoneLabel = `${phoneLat.toFixed(6)}, ${phoneLng.toFixed(6)}`;
            await snapshot.ref.set({
              coordinates: new admin.firestore.GeoPoint(phoneLat, phoneLng),
              location: phoneLabel,
              latitude: phoneLat,
              longitude: phoneLng,
              locationSource: "phone_gps_enriched",
              deviceLocationKept: hasValidAlertCoords
                ? `${coordLat.toFixed(6)}, ${coordLng.toFixed(6)}`
                : "",
            }, {merge: true});
            console.log(`Enriched alert ${alertId} with student phone GPS: ${phoneLabel}`);
          } else if (phoneValid) {
            console.log(
              `Skipped stale phone GPS enrich for alert ${alertId} (ageMs=${phoneAgeMs})`
            );
          }
        } catch (enrichErr) {
          console.error(`Failed to enrich alert ${alertId} with phone GPS:`, enrichErr);
        }
      }

      if (hasValidAlertCoords && sentByDevice && isFreshDeviceGps) {
        if (data.location && !String(data.location).startsWith("0.0000")) {
          deviceUpdate.location = data.location;
        }
        if (data.coordinates) {
          deviceUpdate.coordinates = data.coordinates;
        }
        deviceUpdate.latitude = coordLat;
        deviceUpdate.longitude = coordLng;
        deviceUpdate.locationSource = "device_gps";
        deviceUpdate.lastGpsUpdate = admin.firestore.FieldValue.serverTimestamp();
        deviceUpdate.lastLocationUpdate = admin.firestore.FieldValue.serverTimestamp();
      } else if (!hasValidAlertCoords) {
        try {
          // Prefer student phone coordinates before falling back to device doc.
          let filled = false;
          if (studentUid && studentUid !== deviceId) {
            const userSnap = await admin.firestore().collection("users").doc(studentUid).get();
            const userData = userSnap.exists ? userSnap.data() : null;
            const userCoords = userData && userData.coordinates;
            const phoneLat = userCoords && typeof userCoords.latitude === "number"
              ? userCoords.latitude
              : (userData && typeof userData.latitude === "number" ? userData.latitude : 0);
            const phoneLng = userCoords && typeof userCoords.longitude === "number"
              ? userCoords.longitude
              : (userData && typeof userData.longitude === "number" ? userData.longitude : 0);
            const phoneUpdatedAt = userData &&
              (userData.lastGpsUpdate || userData.lastLocationUpdate);
            const phoneAgeMs = phoneUpdatedAt && phoneUpdatedAt.toDate
              ? (Date.now() - phoneUpdatedAt.toDate().getTime())
              : Number.POSITIVE_INFINITY;
            if ((Math.abs(phoneLat) > 0.0001 || Math.abs(phoneLng) > 0.0001) &&
                Math.abs(phoneLat) <= 90 && Math.abs(phoneLng) <= 180 &&
                phoneAgeMs <= 5 * 60 * 1000) {
              const phoneLabel = `${phoneLat.toFixed(6)}, ${phoneLng.toFixed(6)}`;
              await snapshot.ref.set({
                coordinates: new admin.firestore.GeoPoint(phoneLat, phoneLng),
                location: phoneLabel,
                latitude: phoneLat,
                longitude: phoneLng,
                locationSource: "phone_gps_enriched",
              }, {merge: true});
              filled = true;
              console.log(`Backfilled alert ${alertId} with student phone GPS: ${phoneLabel}`);
            }
          }
          if (!filled) {
            const devSnap = await admin.firestore().collection("devices").doc(deviceId).get();
            const devData = devSnap.exists ? devSnap.data() : null;
            const devCoords = devData && devData.coordinates;
            const devLat = devCoords && typeof devCoords.latitude === "number"
              ? devCoords.latitude
              : (devData && typeof devData.latitude === "number" ? devData.latitude : 0);
            const devLng = devCoords && typeof devCoords.longitude === "number"
              ? devCoords.longitude
              : (devData && typeof devData.longitude === "number" ? devData.longitude : 0);
            const gpsUpdatedAt = devData &&
              (devData.lastGpsUpdate || devData.lastLocationUpdate);
            const gpsAgeMs = gpsUpdatedAt && gpsUpdatedAt.toDate
              ? (Date.now() - gpsUpdatedAt.toDate().getTime())
              : Number.POSITIVE_INFINITY;
            const source = String((devData && (devData.locationSource || devData.gpsSource)) || "")
              .toLowerCase();
            const isLbs = source.includes("lbs") || source.includes("cell");
            // Only backfill from a recent non-LBS device fix — never hours-old cache.
            if (!isLbs &&
                gpsAgeMs <= 3 * 60 * 1000 &&
                (Math.abs(devLat) > 0.0001 || Math.abs(devLng) > 0.0001)) {
              const fallbackLabel = `${devLat.toFixed(6)}, ${devLng.toFixed(6)}`;
              await snapshot.ref.set({
                coordinates: new admin.firestore.GeoPoint(devLat, devLng),
                location: fallbackLabel,
                latitude: devLat,
                longitude: devLng,
                locationSource: "device_cache",
                locationAgeMs: gpsAgeMs,
              }, { merge: true });
              console.log(`Backfilled alert ${alertId} with recent device coordinates: ${fallbackLabel}`);
            } else {
              console.log(
                `Skipped stale/LBS device backfill for alert ${alertId} (ageMs=${gpsAgeMs}, source=${source})`
              );
            }
          }
        } catch (backfillErr) {
          console.error(`Failed to backfill alert ${alertId} from device ${deviceId}:`, backfillErr);
        }
      }
      if (data.type === "voice_help") deviceUpdate.lastVoiceAlertAt = admin.firestore.FieldValue.serverTimestamp();

      if (Object.keys(deviceUpdate).length > 0) {
        try {
          await admin
            .firestore()
            .collection("devices")
            .doc(deviceId)
            .update(deviceUpdate);
          console.log(`Successfully updated location/coordinates for device: ${deviceId}`);
        } catch (error) {
          console.error(`Failed to update device ${deviceId}:`, error);
        }
      }
    }
    if (alertUpdate.status !== "cancelled_false_trigger") {
      try {
        await broadcastAlertToGuardians(snapshot, {...data, ...alertUpdate}, alertId);
      } catch (broadcastErr) {
        console.error(`Guardian broadcast failed for ${alertId}:`, broadcastErr);
      }
    }

    // Post-broadcast speech verification — cancel only if STT rejects distress.
    if (isVoiceHelp && hasAudioClip && !alreadyDeviceConfirmed) {
      try {
        console.log(`[SPEECH AI] Post-broadcast verify for alert ${alertId}...`);
        const speechResult = await verifyVoiceDistressSpeech(data.audioClip);
        const speechPatch = {
          speechVerified: speechResult.isDistress,
          transcript: speechResult.transcript,
          speechConfidence: speechResult.confidence,
          verifiedAt: admin.firestore.FieldValue.serverTimestamp(),
        };
        if (speechResult.isDistress) {
          speechPatch.verificationMessage =
            `Verified distress keyword "${speechResult.transcript}" spoken.`;
          await snapshot.ref.update(speechPatch);
        } else {
          speechPatch.status = "cancelled_false_trigger";
          speechPatch.verificationMessage =
            `Suppressed non-distress speech ("${speechResult.transcript}").`;
          await snapshot.ref.update(speechPatch);
          console.log(`[SPEECH AI REJECTED] Cancelled alert ${alertId} after broadcast.`);
        }
      } catch (speechErr) {
        console.error(`Speech verify failed for ${alertId}:`, speechErr);
      }
    } else if (isVoiceHelp && alreadyDeviceConfirmed && hasAudioClip) {
      // Optional transcript only — do not delay or cancel EI-confirmed HELP.
      verifyVoiceDistressSpeech(data.audioClip).then((speechResult) => {
        return snapshot.ref.update({
          speechVerified: true,
          transcript: speechResult.transcript || "(device-confirmed HELP)",
          speechConfidence: speechResult.confidence || 1,
          verifiedAt: admin.firestore.FieldValue.serverTimestamp(),
          verificationMessage: "On-device HELP confirmed; cloud transcript attached.",
        });
      }).catch((err) => console.error(`Optional STT failed for ${alertId}:`, err));
    }
    return null;
  });

/** Haversine distance in meters (same formula as Flutter ProximityCalculator). */
function haversineMeters(lat1, lon1, lat2, lon2) {
  const toRad = (d) => (d * Math.PI) / 180;
  const R = 6371000;
  const dLat = toRad(lat2 - lat1);
  const dLon = toRad(lon2 - lon1);
  const a =
    Math.sin(dLat / 2) * Math.sin(dLat / 2) +
    Math.cos(toRad(lat1)) *
      Math.cos(toRad(lat2)) *
      Math.sin(dLon / 2) *
      Math.sin(dLon / 2);
  return R * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
}

function asFiniteNumber(value) {
  if (typeof value === "number" && Number.isFinite(value)) return value;
  if (typeof value === "string" && value.trim()) {
    const n = Number(value);
    return Number.isFinite(n) ? n : null;
  }
  return null;
}

function isValidGpsPair(lat, lng) {
  if (lat == null || lng == null) return false;
  if (Math.abs(lat) > 90 || Math.abs(lng) > 180) return false;
  if (Math.abs(lat) < 0.0001 && Math.abs(lng) < 0.0001) return false;
  // Reject Manila demo / placeholder seed used elsewhere in Safewalk.
  if (Math.abs(lat - 14.5995) < 0.005 && Math.abs(lng - 120.9842) < 0.005) {
    return false;
  }
  return true;
}

/** Stay detection thresholds (mirror AppConfig dart-defines). */
const STAY_MIN_MS = Number(process.env.LOCATION_STAY_MIN_MS || 300000); // 5 min
const STAY_RADIUS_M = Number(process.env.LOCATION_STAY_RADIUS_M || 30);
const STAY_EXIT_RADIUS_M = Number(process.env.LOCATION_STAY_EXIT_RADIUS_M || 45);
const STAY_MAX_GAP_MS = Number(process.env.LOCATION_STAY_MAX_GAP_MS || 600000);
const STAY_SAMPLE_INTERVAL_MS = Number(
  process.env.LOCATION_STAY_SAMPLE_INTERVAL_MS || 60000
);

/**
 * Maintain devices/{id}/location_events stay state from each accepted GPS sample.
 * One continuous presence → one STAY doc (updated), not one per sample.
 */
async function updateStayDetectionFromSample(deviceRef, after, deviceDocId, lat, lng, nowMs) {
  const accuracy = asFiniteNumber(after.accuracy ?? after.hdop);
  const deviceId = String(after.deviceId || deviceDocId);
  const studentId = String(after.studentUid || "");
  const parentId = String(after.parentUid || after.registeredByParentUid || "");
  const state = after.activeStayState || null;
  const eventsCol = deviceRef.collection("location_events");

  const openNewCandidate = async () => {
    await deviceRef.update({
      activeStayState: {
        phase: "candidate",
        centerLat: lat,
        centerLng: lng,
        arrivalMs: nowMs,
        lastInsideMs: nowMs,
        weight: 1,
        eventId: null,
        gpsAccuracy: accuracy,
      },
    });
  };

  if (!state || !isValidGpsPair(state.centerLat, state.centerLng)) {
    await openNewCandidate();
    return;
  }

  const gap = nowMs - Number(state.lastInsideMs || state.arrivalMs || nowMs);
  if (gap > STAY_MAX_GAP_MS) {
    if (state.phase === "confirmed" && state.eventId) {
      const arrivalMs = Number(state.arrivalMs || nowMs);
      const departureMs = Number(state.lastInsideMs || arrivalMs);
      await eventsCol.doc(String(state.eventId)).set(
        {
          eventType: "STAY",
          deviceId,
          studentId,
          parentId,
          latitude: state.centerLat,
          longitude: state.centerLng,
          arrivalTime: admin.firestore.Timestamp.fromMillis(arrivalMs),
          departureTime: admin.firestore.Timestamp.fromMillis(departureMs),
          durationSeconds: Math.max(0, Math.floor((departureMs - arrivalMs) / 1000)),
          gpsAccuracy: state.gpsAccuracy ?? accuracy,
          status: "INTERRUPTED",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }
    await openNewCandidate();
    return;
  }

  const dist = haversineMeters(state.centerLat, state.centerLng, lat, lng);
  const radius =
    state.phase === "confirmed" ? STAY_EXIT_RADIUS_M : STAY_RADIUS_M;

  if (dist <= radius) {
    const weight = Number(state.weight || 1) + 1;
    const centerLat =
      (Number(state.centerLat) * (weight - 1) + lat) / weight;
    const centerLng =
      (Number(state.centerLng) * (weight - 1) + lng) / weight;
    const arrivalMs = Number(state.arrivalMs || nowMs);
    const dwellMs = nowMs - arrivalMs;
    let phase = state.phase || "candidate";
    let eventId = state.eventId || null;

    if (phase !== "confirmed" && dwellMs >= STAY_MIN_MS) {
      phase = "confirmed";
      const docRef = eventsCol.doc();
      eventId = docRef.id;
      await docRef.set({
        eventType: "STAY",
        deviceId,
        studentId,
        parentId,
        latitude: centerLat,
        longitude: centerLng,
        arrivalTime: admin.firestore.Timestamp.fromMillis(arrivalMs),
        departureTime: admin.firestore.Timestamp.fromMillis(nowMs),
        durationSeconds: Math.floor(dwellMs / 1000),
        gpsAccuracy: accuracy,
        status: "ONGOING",
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
    } else if (phase === "confirmed" && eventId) {
      await eventsCol.doc(String(eventId)).set(
        {
          latitude: centerLat,
          longitude: centerLng,
          departureTime: admin.firestore.Timestamp.fromMillis(nowMs),
          durationSeconds: Math.floor(dwellMs / 1000),
          gpsAccuracy: accuracy,
          status: "ONGOING",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }

    await deviceRef.update({
      activeStayState: {
        phase,
        centerLat,
        centerLng,
        arrivalMs,
        lastInsideMs: nowMs,
        weight,
        eventId,
        gpsAccuracy: accuracy,
      },
    });
    return;
  }

  // Left the stay area.
  if (state.phase === "confirmed" && state.eventId) {
    const arrivalMs = Number(state.arrivalMs || nowMs);
    const departureMs = Number(state.lastInsideMs || arrivalMs);
    await eventsCol.doc(String(state.eventId)).set(
      {
        eventType: "STAY",
        deviceId,
        studentId,
        parentId,
        latitude: state.centerLat,
        longitude: state.centerLng,
        arrivalTime: admin.firestore.Timestamp.fromMillis(arrivalMs),
        departureTime: admin.firestore.Timestamp.fromMillis(departureMs),
        durationSeconds: Math.max(0, Math.floor((departureMs - arrivalMs) / 1000)),
        gpsAccuracy: state.gpsAccuracy ?? accuracy,
        status: "COMPLETED",
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );

    const moved = haversineMeters(state.centerLat, state.centerLng, lat, lng);
    await eventsCol.add({
      eventType: "MOVEMENT",
      deviceId,
      studentId,
      parentId,
      latitude: state.centerLat,
      longitude: state.centerLng,
      startLatitude: state.centerLat,
      startLongitude: state.centerLng,
      endLatitude: lat,
      endLongitude: lng,
      movementStartTime: admin.firestore.Timestamp.fromMillis(departureMs),
      movementEndTime: admin.firestore.Timestamp.fromMillis(nowMs),
      estimatedDistanceMeters: moved,
      durationSeconds: Math.max(0, Math.floor((nowMs - departureMs) / 1000)),
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  }

  await openNewCandidate();
}

/**
 * Append-only location history when a device document gets a new GNSS/phone GPS fix.
 * Throttled to avoid excessive writes. Does not replace live tracking fields on the device.
 * Stationary samples are accepted on a longer interval so 5-minute stay detection works.
 */
exports.appendDeviceLocationHistory = functions.firestore
  .document("devices/{deviceId}")
  .onUpdate(async (change, context) => {
    const before = change.before.data() || {};
    const after = change.after.data() || {};
    const deviceDocId = context.params.deviceId;

    // Ignore heartbeat-only lastSeen/updatedAt changes — those are not GPS moves.
    const locationKeys = [
      "latitude",
      "longitude",
      "lat",
      "lng",
      "lastGpsUpdate",
      "lastLocationUpdate",
      "locationSource",
      "gpsSource",
      "coordinates",
    ];
    const locationChanged = locationKeys.some(
      (key) => JSON.stringify(before[key]) !== JSON.stringify(after[key])
    );
    if (!locationChanged) return null;

    const lat = asFiniteNumber(after.latitude ?? after.lat);
    const lng = asFiniteNumber(after.longitude ?? after.lng);
    if (!isValidGpsPair(lat, lng)) return null;

    const source = String(after.locationSource || after.gpsSource || "")
      .toLowerCase()
      .trim();
    // Skip cell/LBS and parent phone pins — they distort historical routes and
    // diverge from live device GNSS shown on Live Tracking.
    if (source.includes("lbs") || source.includes("cell")) return null;
    if (source === "phone_gps_exact") return null;

    // Stamp a server clock so Flutter LIVE/STALE does not depend on modem CCLK.
    // lastGpsServerAt is intentionally not in locationKeys, so this re-entry exits early.
    const beforeLat = asFiniteNumber(before.latitude ?? before.lat);
    const beforeLng = asFiniteNumber(before.longitude ?? before.lng);
    const coordsMoved =
      !isValidGpsPair(beforeLat, beforeLng) ||
      Math.abs(beforeLat - lat) > 1e-7 ||
      Math.abs(beforeLng - lng) > 1e-7;
    const beforeSource = String(before.locationSource || before.gpsSource || "")
      .toLowerCase()
      .trim();
    if (coordsMoved || beforeSource !== source || !after.lastGpsServerAt) {
      try {
        await change.after.ref.update({
          lastGpsServerAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      } catch (stampErr) {
        console.warn(
          `Failed to stamp lastGpsServerAt for ${deviceDocId}:`,
          stampErr
        );
      }
    }

    const MIN_INTERVAL_MS = 15000;
    const MIN_DISTANCE_M = 25;
    const lastAt = after.lastLocationHistoryAt && after.lastLocationHistoryAt.toDate
      ? after.lastLocationHistoryAt.toDate()
      : null;
    const lastHistLat = asFiniteNumber(after.lastLocationHistoryLat);
    const lastHistLng = asFiniteNumber(after.lastLocationHistoryLng);
    const nowMs = Date.now();

    if (lastAt) {
      const elapsed = nowMs - lastAt.getTime();
      let moved = Number.POSITIVE_INFINITY;
      if (isValidGpsPair(lastHistLat, lastHistLng)) {
        moved = haversineMeters(lastHistLat, lastHistLng, lat, lng);
      }
      if (moved >= MIN_DISTANCE_M) {
        // Moving: keep tight throttle.
        if (elapsed < MIN_INTERVAL_MS) return null;
      } else {
        // Stationary: sample periodically for stay timing (do not wait for 25m move).
        if (elapsed < STAY_SAMPLE_INTERVAL_MS) return null;
      }
    }

    // Prefer server GPS stamp when present so history matches live freshness.
    // Keep modem lastGpsUpdate as gpsTimestamp when it looks plausible.
    const gpsFixTime =
      after.lastGpsServerAt ||
      after.lastGpsUpdate ||
      after.gpsTimestamp ||
      admin.firestore.FieldValue.serverTimestamp();

    const record = {
      deviceId: String(after.deviceId || deviceDocId),
      deviceDocId,
      studentUid: String(after.studentUid || ""),
      studentProfileId: String(after.studentProfileId || ""),
      parentUid: String(after.parentUid || after.registeredByParentUid || ""),
      latitude: lat,
      longitude: lng,
      accuracy: asFiniteNumber(
        after.accuracy ?? after.hdop ?? after.accuracyMeters
      ),
      speed: asFiniteNumber(after.speed),
      locationSource: String(after.locationSource || after.gpsSource || ""),
      gpsFixStatus: "valid",
      gpsTimestamp: gpsFixTime,
      recordedAt: admin.firestore.FieldValue.serverTimestamp(),
      serverTimestamp: admin.firestore.FieldValue.serverTimestamp(),
    };

    try {
      await change.after.ref.collection("location_history").add(record);

      const studentUid = String(after.studentUid || "").trim();
      if (studentUid) {
        await admin
          .firestore()
          .collection("users")
          .doc(studentUid)
          .collection("location_history")
          .add(record);
      }

      // Throttle markers only — does not clear live GPS fields.
      await change.after.ref.update({
        lastLocationHistoryAt: admin.firestore.FieldValue.serverTimestamp(),
        lastLocationHistoryLat: lat,
        lastLocationHistoryLng: lng,
      });

      await updateStayDetectionFromSample(
        change.after.ref,
        after,
        deviceDocId,
        lat,
        lng,
        nowMs
      );

      console.log(
        `Appended location_history for device ${deviceDocId} @ ${lat},${lng}`
      );
    } catch (err) {
      console.error(
        `Failed to append location_history for ${deviceDocId}:`,
        err
      );
    }
    return null;
  });

