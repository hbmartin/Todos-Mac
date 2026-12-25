plugins { kotlin("jvm") }
repositories { mavenCentral() }
dependencies {
    implementation("org.automerge:automerge:0.0.9")
    implementation("org.bouncycastle:bcprov-jdk18on:1.83")
    implementation("com.fasterxml.jackson.dataformat:jackson-dataformat-cbor:2.18.4")
}
kotlin { jvmToolchain(17) }
