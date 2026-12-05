// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.sync

import android.app.Activity
import android.Manifest
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import android.util.Log
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.OptIn
import androidx.camera.core.CameraSelector
import androidx.camera.core.ExperimentalGetImage
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.mlkit.vision.barcode.BarcodeScannerOptions
import com.google.mlkit.vision.barcode.BarcodeScanning
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.common.InputImage
import com.thepatientzero.yank.BuildConfig
import com.thepatientzero.yank.sync.SyncCrypto
import com.thepatientzero.yank.sync.SyncServerAddress
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTypeScale
import kotlinx.coroutines.delay
import java.util.concurrent.Executors

data class ScannedPairingQr(
    val serverAddress: String,
    val pairingCode: String,
)

fun parsePairingQrPayload(raw: String): ScannedPairingQr? {
    val prefix = "yank-pair:"
    if (!raw.startsWith(prefix)) return null
    val rest = raw.removePrefix(prefix)
    val hashIndex = rest.indexOf('#')
    if (hashIndex <= 0 || hashIndex >= rest.lastIndex) return null
    val rawAddress = rest.substring(0, hashIndex)
    val rawCode = rest.substring(hashIndex + 1)
    if (rawCode.any { it.isWhitespace() || it == '-' }) return null
    return try {
        val address = SyncServerAddress.parse(rawAddress, allowEmulatorHost = BuildConfig.DEBUG).canonical
        val (commitment, capability) = SyncCrypto.decodePairingCode(rawCode)
        ScannedPairingQr(address, SyncCrypto.encodePairingCode(commitment, capability))
    } catch (error: Exception) {
        Log.d(QR_SCANNER_TAG, "Rejected pairing QR payload: ${error.message}")
        null
    }
}

private const val QR_SCANNER_TAG = "YankQrScanner"
private const val INVALID_CODE_CLEAR_MS = 2500L

@OptIn(ExperimentalGetImage::class)
@kotlin.OptIn(ExperimentalMaterial3Api::class)
@Composable
fun QrScannerScreen(
    onScanned: (ScannedPairingQr) -> Unit,
    onClose: () -> Unit,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val yankColors = LocalYankColors.current

    var hasPermission by remember {
        mutableStateOf(
            ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED,
        )
    }
    var permissionRequested by rememberSaveable { mutableStateOf(false) }
    var permanentlyDenied by rememberSaveable { mutableStateOf(false) }
    var showInvalidCode by remember { mutableStateOf(false) }
    var invalidCodeNonce by remember { mutableIntStateOf(0) }
    var delivered by remember { mutableStateOf(false) }
    var cameraError by remember { mutableStateOf<String?>(null) }

    val launcher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.RequestPermission(),
    ) { granted ->
        hasPermission = granted
        if (granted) {
            permanentlyDenied = false
        } else if (permissionRequested) {
            val activity = context.findActivity()
            val canAskAgain = activity?.let {
                ActivityCompat.shouldShowRequestPermissionRationale(it, Manifest.permission.CAMERA)
            } ?: true
            permanentlyDenied = !canAskAgain
        }
    }

    DisposableEffect(lifecycleOwner, context) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                val nowGranted =
                    ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
                hasPermission = nowGranted
                if (nowGranted) {
                    permanentlyDenied = false
                }
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    LaunchedEffect(Unit) {
        if (!hasPermission && !permissionRequested) {
            permissionRequested = true
            launcher.launch(Manifest.permission.CAMERA)
        }
    }

    LaunchedEffect(invalidCodeNonce) {
        if (invalidCodeNonce > 0) {
            showInvalidCode = true
            delay(INVALID_CODE_CLEAR_MS)
            showInvalidCode = false
        }
    }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.surface,
        topBar = {
            TopAppBar(
                title = { Text("Scan QR code") },
                navigationIcon = {
                    IconButton(onClick = onClose) {
                        Icon(Icons.Outlined.Close, contentDescription = "Close")
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.surface,
                ),
            )
        },
    ) { innerPadding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
        ) {
            if (!hasPermission) {
                Column(
                    modifier = Modifier
                        .align(Alignment.Center)
                        .padding(YankSpace.xxxl),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(YankSpace.lg),
                ) {
                    Text(
                        text = if (permanentlyDenied) {
                            "Camera access is turned off for Yank. Allow it in Android Settings, or type the pairing code."
                        } else {
                            "Allow camera access to scan, or type the pairing code."
                        },
                        fontSize = YankTypeScale.input,
                        textAlign = TextAlign.Center,
                    )
                    Button(
                        onClick = {
                            if (permanentlyDenied) {
                                val settingsIntent = Intent(
                                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                    Uri.fromParts("package", context.packageName, null),
                                )
                                runCatching { context.startActivity(settingsIntent) }
                                    .onFailure { error ->
                                        Log.w(QR_SCANNER_TAG, "Unable to open app settings: ${error.message}")
                                    }
                            } else {
                                permissionRequested = true
                                launcher.launch(Manifest.permission.CAMERA)
                            }
                        },
                        shape = RoundedCornerShape(YankRadius.md),
                        colors = ButtonDefaults.buttonColors(
                            containerColor = yankColors.accentFill,
                            contentColor = yankColors.onAccentFill,
                        ),
                        modifier = Modifier.heightIn(min = YankControlTarget.touch),
                    ) {
                        Text(
                            text = if (permanentlyDenied) "Open settings" else "Allow camera",
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                    TextButton(onClick = onClose) {
                        Text("Type code instead")
                    }
                }
            } else if (cameraError != null) {
                Column(
                    modifier = Modifier
                        .align(Alignment.Center)
                        .padding(YankSpace.xxxl),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(YankSpace.lg),
                ) {
                    Text(
                        text = cameraError.orEmpty(),
                        fontSize = YankTypeScale.input,
                        textAlign = TextAlign.Center,
                    )
                    Button(
                        onClick = onClose,
                        shape = RoundedCornerShape(YankRadius.md),
                        colors = ButtonDefaults.buttonColors(
                            containerColor = yankColors.accentFill,
                            contentColor = yankColors.onAccentFill,
                        ),
                        modifier = Modifier.heightIn(min = YankControlTarget.touch),
                    ) {
                        Text("Type code instead", fontWeight = FontWeight.SemiBold)
                    }
                }
            } else {
                val cameraExecutor = remember { Executors.newSingleThreadExecutor() }
                val scanner = remember {
                    BarcodeScanning.getClient(
                        BarcodeScannerOptions.Builder()
                            .setBarcodeFormats(Barcode.FORMAT_QR_CODE)
                            .build(),
                    )
                }
                val cameraState = remember {
                    object {
                        @Volatile var disposed = false
                        var provider: ProcessCameraProvider? = null
                        var preview: Preview? = null
                        var analysis: ImageAnalysis? = null
                    }
                }

                DisposableEffect(Unit) {
                    onDispose {
                        cameraState.disposed = true
                        cameraState.analysis?.clearAnalyzer()
                        val provider = cameraState.provider
                        val preview = cameraState.preview
                        val analysis = cameraState.analysis
                        if (provider != null) {
                            if (preview != null && analysis != null) {
                                provider.unbind(preview, analysis)
                            } else {
                                provider.unbindAll()
                            }
                        }
                        cameraState.provider = null
                        cameraState.preview = null
                        cameraState.analysis = null
                        scanner.close()
                        cameraExecutor.shutdown()
                    }
                }

                AndroidView(
                    modifier = Modifier.fillMaxSize(),
                    factory = { ctx ->
                        val previewView = PreviewView(ctx)
                        val future = ProcessCameraProvider.getInstance(ctx)
                        future.addListener(
                            {
                                if (cameraState.disposed) return@addListener
                                try {
                                    val provider = future.get()
                                    if (cameraState.disposed) return@addListener
                                    val preview = Preview.Builder().build().also {
                                        it.surfaceProvider = previewView.surfaceProvider
                                    }
                                    val analysis = ImageAnalysis.Builder()
                                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                                        .build()
                                    analysis.setAnalyzer(cameraExecutor) { imageProxy ->
                                        val mediaImage = imageProxy.image
                                        if (mediaImage == null || delivered || cameraState.disposed) {
                                            imageProxy.close()
                                            return@setAnalyzer
                                        }
                                        val inputImage = InputImage.fromMediaImage(
                                            mediaImage,
                                            imageProxy.imageInfo.rotationDegrees,
                                        )
                                        scanner.process(inputImage)
                                            .addOnSuccessListener { barcodes ->
                                                if (cameraState.disposed || delivered) return@addOnSuccessListener
                                                for (barcode in barcodes) {
                                                    val raw = barcode.rawValue ?: continue
                                                    val parsed = parsePairingQrPayload(raw)
                                                    if (parsed != null && !delivered) {
                                                        delivered = true
                                                        onScanned(parsed)
                                                        break
                                                    } else if (!delivered) {
                                                        invalidCodeNonce += 1
                                                    }
                                                }
                                            }
                                            .addOnFailureListener { error ->
                                                if (!cameraState.disposed) {
                                                    Log.w(QR_SCANNER_TAG, "Barcode analysis failed: ${error.message}", error)
                                                }
                                            }
                                            .addOnCompleteListener { imageProxy.close() }
                                    }
                                    provider.unbindAll()
                                    if (cameraState.disposed) return@addListener
                                    provider.bindToLifecycle(
                                        lifecycleOwner,
                                        CameraSelector.DEFAULT_BACK_CAMERA,
                                        preview,
                                        analysis,
                                    )
                                    cameraState.provider = provider
                                    cameraState.preview = preview
                                    cameraState.analysis = analysis
                                } catch (error: Exception) {
                                    if (!cameraState.disposed) {
                                        Log.w(QR_SCANNER_TAG, "Camera unavailable for QR scanning: ${error.message}", error)
                                        cameraError = "Camera is unavailable. Type the pairing code instead."
                                    }
                                }
                            },
                            ContextCompat.getMainExecutor(ctx),
                        )
                        previewView
                    },
                )

                if (showInvalidCode) {
                    Surface(
                        shape = RoundedCornerShape(YankRadius.lg),
                        color = MaterialTheme.colorScheme.surface,
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .fillMaxWidth()
                            .padding(YankSpace.xxl),
                    ) {
                        Text(
                            text = "That is not a Yank pairing code.",
                            fontSize = YankTypeScale.input,
                            modifier = Modifier.padding(YankSpace.xl),
                        )
                    }
                }
            }
        }
    }
}

private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}
