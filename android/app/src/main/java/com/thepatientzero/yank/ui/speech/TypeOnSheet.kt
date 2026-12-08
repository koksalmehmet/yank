// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.speech

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.Computer
import androidx.compose.material.icons.outlined.PhoneAndroid
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.sync.SyncDeviceEntry
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType

private val ROW_ICON = 24.dp
/** What the "Type on" choice calls this phone. */
const val TYPE_ON_THIS_PHONE = "This phone"

private val COMPUTER_PLATFORMS = setOf("macOS", "windows", "linux")

/** The paired devices that can type what this phone hears: computers other than this phone. */
internal fun typeOnComputers(devices: List<SyncDeviceEntry>): List<SyncDeviceEntry> =
    devices.filter { !it.isCurrentDevice && it.platform in COMPUTER_PLATFORMS }

/**
 * The "Type on" choice: This phone (when [offerPhone]), then each computer, with a check on the one in use. [selectedId] is the
 * computer's device id, or null for this phone.
 */
@Composable
fun TypeOnChooser(
    computers: List<SyncDeviceEntry>,
    selectedId: String?,
    offerPhone: Boolean,
    onChoose: (String?) -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(modifier = modifier.fillMaxWidth()) {
        Text(
            text = "Type on",
            fontSize = YankType.body,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier.padding(horizontal = YankSpace.s4, vertical = YankSpace.s3),
        )
        Column(modifier = Modifier.verticalScroll(rememberScrollState())) {
            if (offerPhone) {
                TypeOnRow(Icons.Outlined.PhoneAndroid, TYPE_ON_THIS_PHONE, selected = selectedId == null) { onChoose(null) }
            }
            computers.forEach { computer ->
                TypeOnRow(Icons.Outlined.Computer, computer.name, selected = computer.idHex == selectedId) { onChoose(computer.idHex) }
            }
        }
    }
}

/** [TypeOnChooser] in a bottom sheet titled "Type on". */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun TypeOnSheet(
    computers: List<SyncDeviceEntry>,
    selectedId: String?,
    offerPhone: Boolean,
    onChoose: (String?) -> Unit,
    onDismiss: () -> Unit,
) {
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = MaterialTheme.colorScheme.surface,
        shape = RoundedCornerShape(topStart = YankRadius.sheet, topEnd = YankRadius.sheet),
    ) {
        TypeOnChooser(
            computers = computers,
            selectedId = selectedId,
            offerPhone = offerPhone,
            onChoose = onChoose,
            modifier = Modifier.navigationBarsPadding().padding(bottom = YankSpace.s3),
        )
    }
}

@Composable
private fun TypeOnRow(icon: ImageVector, name: String, selected: Boolean, onClick: () -> Unit) {
    val colors = LocalYankColors.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = YankControlTarget.touch)
            .selectable(selected = selected, role = Role.RadioButton, onClick = onClick)
            .padding(horizontal = YankSpace.s4),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(YankSpace.s4),
    ) {
        Icon(imageVector = icon, contentDescription = null, tint = colors.text2, modifier = Modifier.size(ROW_ICON))
        Text(text = name, fontSize = YankType.body, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
        Box(modifier = Modifier.size(ROW_ICON)) {
            if (selected) {
                Icon(imageVector = Icons.Outlined.Check, contentDescription = "In use", tint = colors.accentText, modifier = Modifier.size(ROW_ICON))
            }
        }
    }
}
