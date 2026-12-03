package net.elbriga.remotecam

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.util.Log
import androidx.core.content.ContextCompat

/**
 * Tenta religar o servico apos o boot do aparelho.
 *
 * Em aparelhos antigos (Android 14 ou anterior) isso funciona e a camera volta
 * sozinha. A partir do Android 15 (targetSdk 35+), o sistema PROIBE iniciar um
 * Foreground Service do tipo "camera" a partir de BOOT_COMPLETED; nesse caso
 * capturamos a excecao e apenas registramos no log — o Android 15+ exige um
 * toque manual no app apos cada reboot.
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED) return

        val granted = ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED
        if (!granted) return

        try {
            ContextCompat.startForegroundService(
                context,
                Intent(context, CameraForegroundService::class.java)
            )
            Log.i("RemoteCam", "Servico reiniciado apos o boot")
        } catch (error: Exception) {
            // Esperado no Android 15+ para FGS do tipo camera.
            Log.w("RemoteCam", "Nao foi possivel reiniciar apos o boot: ${error.message}")
        }
    }
}
