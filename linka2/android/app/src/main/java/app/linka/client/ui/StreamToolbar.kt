package app.linka.client.ui

import android.content.Context
import android.view.ViewGroup
import com.google.android.material.button.MaterialButton
import android.util.AttributeSet
import android.widget.LinearLayout
import kotlin.math.roundToInt

/** The parent already deducts cutouts, system bars and outer margins. */
class StreamToolbar(context: Context, attrs: AttributeSet) : LinearLayout(context, attrs) {
    private var stacked: Boolean? = null

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val cap = (560 * resources.displayMetrics.density).roundToInt()
        val available = MeasureSpec.getSize(widthMeasureSpec)
        val width = if (MeasureSpec.getMode(widthMeasureSpec) == MeasureSpec.UNSPECIFIED)
            cap else minOf(cap, available)
        val density = resources.displayMetrics.density
        val compact = width < 414 * density
        if (compact != stacked) {
            stacked = compact
            val group = getChildAt(0) as ViewGroup
            for (i in 0 until group.childCount) {
                val button = group.getChildAt(i) as MaterialButton
                button.iconGravity = if (compact) MaterialButton.ICON_GRAVITY_TEXT_TOP else MaterialButton.ICON_GRAVITY_TEXT_START
                button.iconPadding = ((if (compact) 2 else 6) * density).roundToInt()
                button.iconSize = ((if (compact) 17 else 20) * density).roundToInt()
                button.layoutParams.height = ((if (compact) 54 else 48) * density).roundToInt()
            }
        }
        super.onMeasure(MeasureSpec.makeMeasureSpec(width, MeasureSpec.EXACTLY), heightMeasureSpec)
    }
}
