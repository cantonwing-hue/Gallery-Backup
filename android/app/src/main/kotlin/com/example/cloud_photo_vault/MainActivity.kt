package com.example.cloud_photo_vault

import android.accounts.Account
import android.app.Activity
import android.content.Intent
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.Scope
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Google's native OAuth Picker grants drive.file access to a user-selected
 * existing folder. This is a foreground-only operation.
 * No Drive access token is passed back to Flutter.
 */
class MainActivity : FlutterActivity() {
    private val pickerChannel = "cloud_photo_vault/drive_folder_picker"
    private val pickerRequestCode = 61525
    private var pendingSelection: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, pickerChannel)
            .setMethodCallHandler { call, result ->
                if (call.method != "pickExistingFolder") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val email = call.argument<String>("email")?.trim().orEmpty()
                if (email.isEmpty()) {
                    result.error("NOT_SIGNED_IN", "Connect a Google account first.", null)
                    return@setMethodCallHandler
                }
                if (pendingSelection != null) {
                    result.error("PICKER_BUSY", "A Drive folder picker is already open.", null)
                    return@setMethodCallHandler
                }
                pendingSelection = result
                openDriveFolderPicker(email)
            }
    }

    private fun openDriveFolderPicker(email: String) {
        try {
            val request = AuthorizationRequest.builder()
                .setRequestedScopes(listOf(Scope("https://www.googleapis.com/auth/drive.file")))
                .setAccount(Account(email, "com.google"))
                .setOptOutIncludingGrantedScopes(true)
                .setPrompt(AuthorizationRequest.Prompt.CONSENT)
                .addResourceParameter(
                    AuthorizationRequest.ResourceParameter.PICKER_OAUTH_TRIGGER,
                    "true"
                )
                .addResourceParameter(
                    AuthorizationRequest.ResourceParameter.PICKER_ALLOW_FOLDER_SELECTION,
                    "true"
                )
                .addResourceParameter(
                    AuthorizationRequest.ResourceParameter.PICKER_MIMETYPES,
                    "application/vnd.google-apps.folder"
                )
                .build()

            Identity.getAuthorizationClient(this).authorize(request)
                .addOnSuccessListener { authorization ->
                    if (authorization.hasResolution()) {
                        try {
                            startIntentSenderForResult(
                                authorization.pendingIntent!!.intentSender,
                                pickerRequestCode, null, 0, 0, 0
                            )
                        } catch (error: Exception) {
                            failPicker("PICKER_LAUNCH_FAILED", error.message ?: error.toString())
                        }
                    } else {
                        completePicker(authorization)
                    }
                }
                .addOnFailureListener { error ->
                    failPicker("PICKER_AUTH_FAILED", error.message ?: error.toString())
                }
        } catch (error: Exception) {
            failPicker("PICKER_SETUP_FAILED", error.message ?: error.toString())
        }
    }

    @Suppress("DEPRECATION")
    @Deprecated("Called by Android for this PendingIntent authorization flow")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != pickerRequestCode) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        if (resultCode != Activity.RESULT_OK || data == null) {
            pendingSelection?.success(null)
            pendingSelection = null
            return
        }
        try {
            completePicker(Identity.getAuthorizationClient(this)
                .getAuthorizationResultFromIntent(data))
        } catch (error: Exception) {
            failPicker("PICKER_RESULT_FAILED", error.message ?: error.toString())
        }
    }

    private fun completePicker(authorization: AuthorizationResult) {
        val selected = authorization.tokenResponseParams
            ?.getString("picked_file_ids")
            ?.split(",")
            ?.map { it.trim() }
            ?.firstOrNull { it.isNotEmpty() }
        pendingSelection?.success(selected)
        pendingSelection = null
    }

    private fun failPicker(code: String, detail: String) {
        pendingSelection?.error(code, detail, null)
        pendingSelection = null
    }

    override fun onDestroy() {
        pendingSelection?.error("PICKER_CLOSED", "The picker was closed.", null)
        pendingSelection = null
        super.onDestroy()
    }
}
