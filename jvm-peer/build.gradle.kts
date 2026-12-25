plugins {
    kotlin("jvm") version "2.3.20"
    application
}
repositories { mavenCentral() }
dependencies {
    implementation(project(":sync-core"))
    implementation("org.automerge:automerge:0.0.9")
    implementation("org.automerge:automerge-websocket:0.0.9")
    implementation("org.jmdns:jmdns:3.6.2")
    testImplementation(kotlin("test"))
    testImplementation("com.fasterxml.jackson.dataformat:jackson-dataformat-cbor:2.18.4")
    testImplementation("com.fasterxml.jackson.core:jackson-databind:2.18.4")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}
application { mainClass.set("PeerKt") }
tasks.test { useJUnitPlatform() }
kotlin { jvmToolchain(17) }
