package app.linka.client.ui

import java.net.URI

data class PairLink(val host: String, val port: Int, val id: String, val secret: String) {
    companion object {
        fun parse(contents: String): PairLink? = runCatching {
            val uri = URI(contents)
            require(uri.scheme == "linka" && uri.rawAuthority == "pair" && uri.path.isEmpty())
            val fields = uri.rawQuery.split("&").associate { it.substringBefore("=") to it.substringAfter("=") }
            val host = fields.getValue("h")
            val octets = host.split(".")
            require(octets.size == 4 && octets.all { it.matches(Regex("[0-9]{1,3}")) && it.toInt() <= 255 })
            val port = fields.getValue("p").toInt()
            require(port in 1..65535)
            val id = fields.getValue("id")
            val secret = fields.getValue("t")
            require(id.matches(Regex("[a-fA-F0-9]{32}")) && secret.matches(Regex("[a-fA-F0-9]{64}")))
            PairLink(host, port, id, secret)
        }.getOrNull()
    }
}
