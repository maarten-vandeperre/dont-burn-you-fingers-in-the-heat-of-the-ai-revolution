// coffee-stock MCP server, Java edition: Quarkus 3.40 + Quarkiverse MCP server (Streamable HTTP at /mcp)
plugins {
    java
    id("io.quarkus")
}

val quarkusPlatformGroupId: String by project
val quarkusPlatformVersion: String by project
val quarkusMcpServerVersion: String by project

group = "org.acme.coffee"
version = "1.0.0"

repositories {
    mavenCentral()
    mavenLocal()
}

dependencies {
    implementation(enforcedPlatform("$quarkusPlatformGroupId:quarkus-bom:$quarkusPlatformVersion"))
    implementation("io.quarkiverse.mcp:quarkus-mcp-server-http:$quarkusMcpServerVersion")
    implementation("io.quarkus:quarkus-jackson")
    implementation("io.quarkus:quarkus-opentelemetry")      // traces: HTTP server span + our DB spans
    implementation("io.quarkus:quarkus-smallrye-health")
    implementation("io.quarkus:quarkus-logging-json")
    testImplementation("io.quarkus:quarkus-junit5")
}

java {
    toolchain { languageVersion.set(JavaLanguageVersion.of(25)) }
}

tasks.withType<JavaCompile>().configureEach {
    options.encoding = "UTF-8"
    options.release.set(25)
    options.compilerArgs.add("-parameters")
}
