package app.linka.client.ui

import android.app.Activity
import android.os.Build
import android.view.View
import androidx.core.view.WindowCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat

fun Activity.fitSystemBars(view: View, reserveBars: Boolean = false) {
    // The dark root fills the navigation inset, including side bars in landscape.
    WindowCompat.getInsetsController(window, view).isAppearanceLightNavigationBars = false
    if (Build.VERSION.SDK_INT >= 29) window.isNavigationBarContrastEnforced = false
    ViewCompat.setOnApplyWindowInsetsListener(view) { v, insets ->
        val types = WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout()
        val edges = if (reserveBars) insets.getInsetsIgnoringVisibility(types) else insets.getInsets(types)
        v.setPadding(edges.left, edges.top, edges.right, edges.bottom)
        insets
    }
}
